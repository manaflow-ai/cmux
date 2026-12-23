#if os(iOS) && DEBUG
public import CmuxMobileModel
import CmuxMobileRealtime
import Foundation
import Observation
import PushKit
import UIKit

/// Chief calls the person when an agent starts waiting on them (Settings → Chief Calls → Calls
/// from Chief). Watches the agents the app already shows; ``ChiefRingRules`` decides. Event driven.
///
/// iOS suspends the app soon after it leaves the screen. From then on only a VoIP push rings
/// (``ChiefVoIPPush``), which needs a build signed for push.
@MainActor
public final class ChiefIncomingCalls {
    public static let shared = ChiefIncomingCalls()

    private let call: ChiefLiveCall
    private let preferences: VoiceCallPreferences
    private var store: AppStore?
    private var rules = ChiefRingRules()
    /// The wait the phone last rang about, and that ring.
    private var ringing: (wait: String, call: UUID)?
    /// A push rang the phone about a wait of this kind; it names no agent the app knows. `isSeen`: the
    /// app has loaded such a wait since.
    private var pushed: (kind: ChiefRingAsk.Kind, call: UUID, isSeen: Bool)?
    private var generation = 0

    init(call: ChiefLiveCall = .shared, preferences: VoiceCallPreferences = .shared) {
        self.call = call
        self.preferences = preferences
    }

    /// The phone's VoIP token, or nil when calls are off: the shell registers it with the service.
    public var onVoIPToken: (@MainActor (Data?) -> Void)? {
        get { ChiefVoIPPush.shared.tokenChanged }
        set { ChiefVoIPPush.shared.tokenChanged = newValue }
    }

    /// At launch, before any screen: a VoIP push can be what starts the app, and iOS stops sending
    /// them to an app that takes one and reports no call.
    public func registerAtLaunch(isOffered: Bool) {
        ChiefVoIPPush.shared.update(isWanted: isOffered && preferences.callsWhenNeeded)
    }

    /// The account signed out: nothing rings, and the next person here turns calls on themselves.
    public func signedOut() {
        watch(nil)
        preferences.callsWhenNeeded = false
        call.lastWaitRing = nil
    }

    /// The signed-in account's agents; nil when signed out or calls are off.
    public func watch(_ store: AppStore?) {
        generation += 1
        self.store = store
        rules = ChiefRingRules()
        ringing = nil
        pushed = nil
        ChiefVoIPPush.shared.update(isWanted: store != nil && preferences.callsWhenNeeded)
        observe(generation)
    }

    private func observe(_ generation: Int) {
        guard generation == self.generation, let store else { return }
        var macs: Set<String> = []
        let waiting = withObservationTracking {
            _ = preferences.callsWhenNeeded
            macs = Set(store.workspaces.map(\.macID))
            return Self.waiting(in: store)
        } onChange: {
            Task { @MainActor [weak self] in self?.observe(generation) }
        }
        ChiefVoIPPush.shared.update(isWanted: preferences.callsWhenNeeded)
        if let ringing, !waiting.contains(where: { $0.id == ringing.wait }) {
            // Answered on the Mac: stop ringing.
            self.ringing = nil
            call.stopRinging(ringing.call)
        }
        if let pushed {
            let isWaiting = waiting.contains { $0.kind == pushed.kind }
            if isWaiting { self.pushed?.isSeen = true }
            if !isWaiting, pushed.isSeen {
                self.pushed = nil
                call.stopRinging(pushed.call)
            }
        }
        // No rows is a list not loaded (or a Mac gone), not agents that stopped waiting.
        guard !macs.isEmpty else { return }
        let ask = rules.next(waiting: waiting, macs: macs, isEnabled: preferences.callsWhenNeeded && call.canRing && !call.rangJustNow,
                             appIsActive: UIApplication.shared.applicationState == .active,
                             isOnCall: call.isOnCall, now: Date())
        guard let ask else { return }
        let id = UUID()
        ringing = (ask.id, id)
        call.lastWaitRing = Date()
        Task { [call] in await call.ring(about: ask.reason, id: id) }
    }

    /// A push is about to ring the phone as `call`.
    func willRing(for kind: ChiefRingAsk.Kind, call: UUID) {
        pushed = (kind, call, false)
        // The wait may be loaded already.
        generation += 1
        observe(generation)
    }

    /// Agents that ask or need permission; one that waits with nothing asked (a finished turn) is not.
    static func waiting(in store: AppStore) -> [ChiefRingAsk] {
        store.workspaces.flatMap { workspace -> [ChiefRingAsk] in
            guard workspace.tabStubs.contains(where: { $0.agentStatus == .waiting }) else { return [] }
            return workspace.tabs.compactMap { tab in
                guard tab.agentStatus == .waiting, let waitingFor = tab.waitingFor else { return nil }
                let kind: ChiefRingAsk.Kind = waitingFor == .permission ? .permission : .question
                return ChiefRingAsk(id: "\(tab.id):\(kind.rawValue)", kind: kind, agent: tab.agentName, workspace: workspace.title, mac: workspace.macID)
            }
        }
    }

    /// Settings' Try It: rings in `seconds`, long enough to lock the phone first.
    public func tryIt(after seconds: Int = 5) {
        // The app keeps running for the wait after the phone locks.
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "chief-call-try") {
            UIApplication.shared.endBackgroundTask(background)
        }
        // task-owner: one bounded wait the person asked for
        Task { [call] in
            try? await Task.sleep(for: .seconds(seconds))
            await call.ring(about: "they asked you to call, to try it out")
            UIApplication.shared.endBackgroundTask(background)
        }
    }
}

/// The VoIP push that rings a suspended or closed app. Registers only in a build signed for push,
/// while Calls from Chief is on.
@MainActor
final class ChiefVoIPPush: NSObject {
    static let shared = ChiefVoIPPush()

    /// The VoIP token, or nil when there is none any more; the shell registers it with the service.
    var tokenChanged: (@MainActor (Data?) -> Void)? {
        // The token can arrive before the shell that registers it.
        didSet { if let token { tokenChanged?(token) } }
    }
    private var token: Data?
    private var registry: PKPushRegistry?

    func update(isWanted: Bool, canPush: Bool = BuildCapabilities.current.push) {
        guard canPush else { return }
        if isWanted, registry == nil {
            let registry = PKPushRegistry(queue: .main)
            registry.delegate = self
            registry.desiredPushTypes = [.voIP]
            self.registry = registry
        } else if !isWanted, let registry {
            registry.desiredPushTypes = []
            self.registry = nil
            token = nil
            tokenChanged?(nil)
        }
    }
}

// The registry's queue is the main queue (above).
extension ChiefVoIPPush: @preconcurrency PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        token = pushCredentials.token
        tokenChanged?(pushCredentials.token)
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        token = nil
        tokenChanged?(nil)
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType,
                      completion: @escaping () -> Void) {
        let push = ChiefRingPush(payload: payload.dictionaryPayload)
        // iOS ends an app that takes a VoIP push and reports no call, so every push rings.
        // At once, not on the next turn, where Swift can: iOS wants the call reported from here.
        let ring: @MainActor () async -> Void = {
            await ChiefLiveCall.shared.ringForPush(push)
            completion()
        }
        if #available(iOS 26, *) { Task.immediate { await ring() } } else { Task { await ring() } }
    }
}
#endif
