#if os(iOS)
import AVFoundation
public import CmuxMobileChief
public import CmuxMobileModel
public import CmuxMobileRealtime
import CryptoKit
import Foundation
import Observation
import UIKit

/// The app's live Chief call: starts it (or says a key is missing), holds
/// the one call that may run at a time, minimizes it to the pill and back,
/// and passes the called Chief's new chat messages to the call while it runs.
///
/// A call is to one Chief, the one the user called (``start(chief:)``), and
/// sees and writes only that Chief's conversation (``ChiefCallToolbox``).
///
/// The call talks to OpenAI's Realtime API from the phone with the user's
/// own key (Settings → Chief Calls); the key is read from the Keychain for
/// each call and is not kept in memory between calls.
@MainActor
@Observable
public final class ChiefLiveCall {
    public static let shared = ChiefLiveCall()

    /// The current or just-ended call; nil once its screen is closed.
    public private(set) var session: VoiceCallSession?
    /// The call runs with its screen closed; the shell shows the pill.
    public var isMinimized = false
    /// The call screen is up.
    public var showsScreen: Bool { session != nil && !isMinimized }
    /// The Chief this call is to; nil with no call.
    public private(set) var chief: ChiefSession?
    /// Its name and avatar, as they were when the call started.
    public private(set) var chiefName = "Chief"
    public private(set) var chiefAvatar = "C"

    @ObservationIgnored public let keys: OpenAIKeyModel
    @ObservationIgnored public let preferences: VoiceCallPreferences
    @ObservationIgnored private let sources: ChiefSources
    @ObservationIgnored private var store: AppStore?
    @ObservationIgnored private var accountID: String?
    @ObservationIgnored private var userName: String?
    /// Chief messages already passed to (or present before) the call.
    @ObservationIgnored private var seenChiefMessages: Set<String> = []
    @ObservationIgnored private var toolbox: ChiefCallToolbox?
    /// Shows a workspace or a screen (the signed-in shell).
    @ObservationIgnored public var navigator: ChiefCallNavigator?
    #if DEBUG
    /// The call in the phone's own call system (CallKit).
    @ObservationIgnored private lazy var provider: any SystemCallProvider = Self.makeProvider()
    /// Made by the first call or ring: an app with calls off never meets the call system.
    @ObservationIgnored private var madePhone: SystemCallCoordinator?
    private var phone: SystemCallCoordinator {
        if let madePhone { return madePhone }
        let phone = makePhone()
        madePhone = phone
        return phone
    }
    /// The Chief being called, from the tap to the system's go-ahead.
    @ObservationIgnored private var dialing: ChiefSession?
    /// What an incoming call is about, told to Chief's voice when it is answered.
    @ObservationIgnored private var ringingAbout: String?
    /// When Chief last rang about a waiting agent (not a try-out).
    @ObservationIgnored var lastWaitRing: Date?
    #endif

    public init(sources: ChiefSources = .shared, keys: OpenAIKeyModel = .shared,
                preferences: VoiceCallPreferences = .shared) {
        self.sources = sources
        self.keys = keys
        self.preferences = preferences
    }

    /// The signed-in shell's data; a sign-out ends a running call.
    public func configure(store: AppStore, accountID: String?, userName: String?) {
        self.store = store
        self.userName = userName
        if accountID != self.accountID {
            self.accountID = accountID
            keys.selectAccount(accountID)
            close()
            #if DEBUG
            // Simulator verification: CMUX_MOBILE_CALL_SEED_KEY stores that key unchecked (the real
            // WebRTC path against OpenAI); the scripted demo call stores a placeholder that only
            // passes the key gate. Neither exists outside DEBUG builds.
            if accountID != nil, !keys.hasKey {
                if let seed = ProcessInfo.processInfo.environment["CMUX_MOBILE_CALL_SEED_KEY"], !seed.isEmpty {
                    keys.storeForDemo(seed)
                } else if ScriptedVoiceCallLink.requested() != nil {
                    keys.storeForDemo("sk-demo-scripted-call-0000")
                }
            }
            #endif
        }
    }

    /// Calls `chief`, or brings back the call to it that runs. A call to another
    /// Chief ends first: a call is never to one Chief while the user asked for
    /// another. Nil (the Action Button, Siri, Settings) brings back the call that
    /// runs, whichever Chief it is to, or calls the default Chief (``ChiefSources/primary``).
    /// - Returns: False when there is no OpenAI key for this account (the
    ///   caller opens Settings → Chief Calls).
    @discardableResult
    public func start(chief requested: ChiefSession? = nil) -> Bool {
        #if DEBUG
        if let session, !session.hasEnded {
            if requested.map(isCalling) ?? true {
                isMinimized = false
                return true
            }
            session.hangUp()
            self.session = nil
            chief = nil
            toolbox = nil
        }
        guard store != nil, keys.hasKey else { return false }
        // Asked for already: the system is about to start it, or it is ringing.
        guard phone.call == nil, dialing == nil else { return true }
        let target = requested ?? sources.primary
        dialing = target
        let name = ChiefCallToolbox.name(of: target)
        // task-owner: one request to the phone's call system, answered at once
        Task { [weak self] in
            guard let self else { return }
            let placed = await self.phone.place(name: name)
            // The system won't take the call (or has no call system): it runs in the app alone.
            // Taken, the target waits for the system's start action, which may come after this.
            guard !placed, self.dialing === target else { return }
            self.dialing = nil
            self.begin(target, system: nil)
        }
        return true
        #else
        // Release has no microphone (``VoiceBuild``): no call, no microphone prompt, no Settings page.
        return true
        #endif
    }

    #if DEBUG
    /// Opens the call to `target`. `system` is the phone's call it belongs to; nil without one.
    @discardableResult
    private func begin(_ target: ChiefSession, system: SystemCallCoordinator.Call?) -> Bool {
        guard let store, let key = keys.key() else { return false }
        // One audio line at a time: a call ends voice mode.
        AgentVoiceMode.shared.stop()
        let incoming = system?.direction == .incoming
        if system != nil { ChiefCallAudio.shared.begin(startedInApp: !incoming) }
        let toolbox = ChiefCallToolbox(chief: target, store: store, userName: userName, navigator: navigator)
        let opening = (incoming ? ringingAbout : nil).map(VoiceCallSessionConfig.calledAbout) ?? VoiceCallSessionConfig.greeting
        ringingAbout = nil
        let config = VoiceCallSessionConfig(model: preferences.modelID, voice: preferences.voiceID,
                                            instructions: toolbox.briefing().instructions(now: Date()), opening: opening)
        let session = VoiceCallSession(link: makeLink(apiKey: key, systemCall: system != nil), toolbox: toolbox, config: config)
        session.onLive = { [weak self] in self?.madePhone?.connected() }
        session.onEnd = { [weak self, weak session] failure in
            ChiefCallAudio.shared.finish()
            guard let self, let session, self.session === session else { return }
            self.madePhone?.ended(failed: failure != nil)
            guard self.isMinimized else { return }
            // Ended while minimized: a failure comes back on screen (what happened, Try Again);
            // a goodbye just closes, and the pill goes away.
            if failure != nil { self.isMinimized = false } else { self.close() }
        }
        if system != nil {
            ChiefCallAudio.shared.onSpeakerRoute = { [weak session] in session?.speakerMoved($0) }
        }
        self.session = session
        self.toolbox = toolbox
        chief = target
        chiefName = toolbox.chiefName
        chiefAvatar = target.avatar
        isMinimized = false
        seenChiefMessages = Set(target.store.newestLoaded.map(\.id))
        Task { [weak self] in
            guard await Self.microphoneAllowed() else {
                session.abort(.microphoneDenied)
                return
            }
            await session.start()
            self?.watchChief(for: session, toolbox: toolbox)
        }
        return true
    }

    /// CallKit, except on a Simulator, which can't host a system call.
    private static func makeProvider() -> any SystemCallProvider {
        #if targetEnvironment(simulator)
        if !SimulatorCallProvider.usesCallKit { return SimulatorCallProvider.shared }
        #endif
        return CallKitCallProvider()
    }

    private func makePhone() -> SystemCallCoordinator {
        let phone = SystemCallCoordinator(provider: provider)
        phone.onBegin = { [weak self] call in
            guard let self else { return false }
            let target = self.dialing ?? self.sources.primary
            self.dialing = nil
            return self.begin(target, system: call)
        }
        phone.onEnd = { [weak self] _ in
            // Hung up here, on the Lock Screen or on AirPods; or declined.
            self?.ringingAbout = nil
            self?.dialing = nil
            self?.session?.hangUp()
        }
        phone.onMute = { [weak self] in self?.session?.setMuted($0) }
        phone.onHold = { [weak self] in self?.session?.setHeld($0) }
        phone.onAudio = { ChiefCallAudio.shared.systemChanged(active: $0) }
        return phone
    }

    /// Chief calls the person about `reason`. False when it can't: no key, no microphone (neither
    /// can be asked for on a Lock Screen), a call already up, or the system won't ring (a Focus).
    @discardableResult
    public func ring(about reason: String, id: UUID = UUID()) async -> Bool {
        guard canRing, phone.call == nil else { return false }
        ringingAbout = reason
        let rang = await phone.ring(name: ChiefCallToolbox.name(of: sources.primary), id: id)
        if !rang { ringingAbout = nil }
        return rang
    }

    /// A VoIP push arrived: iOS requires a call for each one. One that can't be answered (signed
    /// out, no key, a call already up) or isn't needed (cmux is in front, or Chief rang about a wait
    /// just now) rings nobody: it is reported and ended at once.
    func ringForPush(_ push: ChiefRingPush?) async {
        let reason = push?.kind == .permission ? "an agent needs permission to go on" : "an agent has a question"
        if canRing, !rangJustNow, UIApplication.shared.applicationState != .active {
            lastWaitRing = Date()
            let id = UUID()
            ChiefIncomingCalls.shared.willRing(for: push?.kind ?? .question, call: id)
            if await ring(about: reason, id: id) { return }
        }
        let refused = UUID()
        try? await provider.ring(refused, name: chiefName)
        provider.reportEnded(refused, .failed)
    }

    /// Whether an incoming call could be answered now.
    public var canRing: Bool {
        store != nil && keys.hasKey && dialing == nil && (session?.hasEnded ?? true)
            && AVAudioApplication.shared.recordPermission == .granted
            && !CallKitCallProvider.systemHasCall
    }

    /// Chief rang about a wait within ``ChiefRingRules/cooldown``, from the app or a push: both
    /// can hear of the same one.
    var rangJustNow: Bool {
        lastWaitRing.map { Date().timeIntervalSince($0) < ChiefRingRules.cooldown } ?? false
    }

    /// A call is ringing, starting or running.
    public var isOnCall: Bool { madePhone?.call != nil || dialing != nil || session.map { !$0.hasEnded } == true }

    /// What it was ringing about was answered on the Mac or in the app.
    public func stopRinging(_ id: UUID) { madePhone?.stopRinging(.answeredElsewhere, id: id) }
    #endif

    /// The phone's call system holds this call, and may give it back.
    public var isHeldBySystem: Bool {
        #if DEBUG
        madePhone?.call?.isHeld == true
        #else
        false
        #endif
    }

    /// Takes the call off hold; the other call, if one is up, goes on hold.
    public func resume() {
        #if DEBUG
        Task { await madePhone?.resume() }
        #endif
    }

    /// Hangs up, as the End button on the Lock Screen does.
    public func hangUp() {
        #if DEBUG
        if let madePhone, madePhone.call != nil {
            Task { await madePhone.hangUp() }
            return
        }
        #endif
        if let session, !session.hasEnded { session.hangUp() }
    }

    /// Mutes here and on the system's call screen together.
    public func setMuted(_ muted: Bool) {
        #if DEBUG
        if let madePhone, madePhone.call != nil {
            Task { await madePhone.setMuted(muted) }
            return
        }
        #endif
        session?.setMuted(muted)
    }

    /// The account signed out: hang up, close the screen, forget the account's key.
    public func signedOut() {
        configure(store: store ?? AppStore(teams: [], activeTeamID: "", workspaces: [], feed: []), accountID: nil, userName: nil)
        isMinimized = false
    }

    /// Closes an ended call's screen, or hangs up and closes.
    public func close() {
        hangUp()
        if let session, !session.hasEnded { session.hangUp() }
        session = nil
        chief = nil
        toolbox = nil
        isMinimized = false
    }

    /// Whether the running call is to `chief`, and still to the same Chief
    /// (the Cloud session can switch to another of the account's Chiefs).
    public func isCalling(_ chief: ChiefSession) -> Bool {
        guard let toolbox, self.chief === chief else { return false }
        return toolbox.isScoped
    }

    /// Tries an ended call again with the same settings, to the same Chief; when
    /// its session shows another Chief now, the call screen closes instead.
    public func retry() {
        let again = chief
        guard toolbox?.isScoped ?? true else {
            close()
            return
        }
        session = nil
        start(chief: again)
    }

    #if DEBUG
    private func makeLink(apiKey: String, systemCall: Bool) -> any VoiceCallLink {
        if let script = ScriptedVoiceCallLink.requested() { return script }
        return WebRTCVoiceCallLink(apiKey: apiKey, safetyIdentifier: accountID.map(Self.safetyIdentifier), systemCall: systemCall)
    }
    #endif

    /// OpenAI's safety identifier: a hash of the cmux account, never the id.
    static func safetyIdentifier(_ accountID: String) -> String {
        SHA256.hash(data: Data("cmux-chief-call:\(accountID)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    #if DEBUG
    private static func microphoneAllowed() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: true
        case .denied: false
        default: await AVAudioApplication.requestRecordPermission()
        }
    }
    #endif

    /// Passes each new message of the called Chief to the call while it is
    /// live. Event driven: re-armed on every change of that Chief's last message.
    private func watchChief(for session: VoiceCallSession, toolbox: ChiefCallToolbox) {
        guard self.session === session, !session.hasEnded, let chief else { return }
        withObservationTracking {
            _ = chief.lastMessage
            _ = chief.identity
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.session === session, !session.hasEnded else { return }
                self.passNewChiefMessages(to: session, toolbox: toolbox)
                self.watchChief(for: session, toolbox: toolbox)
            }
        }
    }

    private func passNewChiefMessages(to session: VoiceCallSession, toolbox: ChiefCallToolbox) {
        // The session shows another Chief now: its messages are not this call's.
        guard toolbox.isScoped, let chief else { return }
        let store = chief.store
        for message in store.newestLoaded where !seenChiefMessages.contains(message.id) {
            guard message.seq != nil else { continue }
            seenChiefMessages.insert(message.id)
            guard message.senderID != store.meID, !message.text.isEmpty, message.unsentAt == nil else { continue }
            // A long reply is cut for the ear; read_chief_messages has more.
            session.chiefReplied(String(message.text.prefix(2000)))
        }
    }
}
#endif
