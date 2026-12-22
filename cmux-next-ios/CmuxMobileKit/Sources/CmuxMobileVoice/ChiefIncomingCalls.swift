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
    /// The wait the phone is ringing about.
    private var ringing: String?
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

    /// The signed-in account's agents; nil when signed out or calls are off.
    public func watch(_ store: AppStore?) {
        generation += 1
        self.store = store
        rules = ChiefRingRules()
        ringing = nil
        ChiefVoIPPush.shared.update(isWanted: store != nil && preferences.callsWhenNeeded)
        observe(generation)
    }

    private func observe(_ generation: Int) {
        guard generation == self.generation, let store else { return }
        let waiting = withObservationTracking {
            _ = preferences.callsWhenNeeded
            return Self.waiting(in: store)
        } onChange: {
            Task { @MainActor [weak self] in self?.observe(generation) }
        }
        ChiefVoIPPush.shared.update(isWanted: preferences.callsWhenNeeded)
        if let ringing, !waiting.contains(where: { $0.id == ringing }) {
            // Answered on the Mac: stop ringing.
            self.ringing = nil
            call.stopRinging()
        }
        let ask = rules.next(waiting: waiting, isEnabled: preferences.callsWhenNeeded && call.canRing,
                             appIsActive: UIApplication.shared.applicationState == .active,
                             isOnCall: call.isOnCall, now: Date())
        guard let ask else { return }
        ringing = ask.id
        Task { [call] in await call.ring(about: ask.reason) }
    }

    /// Agents that ask or need permission; one that waits with nothing asked (a finished turn) is not.
    static func waiting(in store: AppStore) -> [ChiefRingAsk] {
        store.workspaces.flatMap { workspace -> [ChiefRingAsk] in
            guard workspace.tabStubs.contains(where: { $0.agentStatus == .waiting }) else { return [] }
            return workspace.tabs.compactMap { tab in
                guard tab.agentStatus == .waiting, let waitingFor = tab.waitingFor else { return nil }
                let kind: ChiefRingAsk.Kind = waitingFor == .permission ? .permission : .question
                return ChiefRingAsk(id: "\(tab.id):\(kind.rawValue)", kind: kind, agent: tab.agentName, workspace: workspace.title)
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
    var tokenChanged: (@MainActor (Data?) -> Void)?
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
            tokenChanged?(nil)
        }
    }
}

// The registry's queue is the main queue (above).
extension ChiefVoIPPush: @preconcurrency PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        tokenChanged?(pushCredentials.token)
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        tokenChanged?(nil)
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType,
                      completion: @escaping () -> Void) {
        let push = ChiefRingPush(payload: payload.dictionaryPayload)
        // iOS ends an app that takes a VoIP push and reports no call, so every push rings.
        Task {
            await ChiefLiveCall.shared.ringForPush(push)
            completion()
        }
    }
}
#endif
