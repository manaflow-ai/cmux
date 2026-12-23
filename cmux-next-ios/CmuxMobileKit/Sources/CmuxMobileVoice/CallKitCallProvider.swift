#if os(iOS) && DEBUG
import AVFoundation
import CallKit
import CmuxMobileRealtime
import Foundation
import OSLog
import UIKit

private let log = Logger(subsystem: "dev.cmux.mobile", category: "chief-callkit")

/// Chief calls in the phone's own call system: the incoming call screen, the Lock Screen, the
/// Dynamic Island, headset and car buttons, Recents-free (a Chief call is not a phone number).
/// Glue only: ``SystemCallCoordinator`` decides, this carries requests and answers across.
///
/// In DEV builds only, with the rest of voice (``VoiceBuild``): CallKit needs the `voip` background
/// mode, which project.yml adds where the microphone is.
@MainActor
final class CallKitCallProvider: NSObject, SystemCallProvider {
    var perform: (@MainActor (SystemCallAction) -> Bool)?
    var audioChanged: (@MainActor (Bool) -> Void)?
    var didReset: (@MainActor () -> Void)?
    var othersEnded: (@MainActor () -> Void)?

    private let provider: CXProvider
    private let controller = CXCallController(queue: .main)

    override init() {
        let configuration = CXProviderConfiguration()
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportsVideo = false
        configuration.supportedHandleTypes = [.generic]
        // A call is to a Chief in the app; Recents could only offer a call back with no app context.
        configuration.includesCallsInRecents = false
        configuration.iconTemplateImageData = Self.icon
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: .main)
        Self.observer.setDelegate(self, queue: .main)
    }

    /// The cmux button on the system's call screen: a 40 pt template of the app's prompt mark.
    private static var icon: Data? {
        let size = CGSize(width: 40, height: 40)
        let symbol = UIImage(systemName: "chevron.right.2",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .bold))
        return UIGraphicsImageRenderer(size: size).image { _ in
            guard let symbol else { return }
            symbol.withTintColor(.black).draw(at: CGPoint(x: (size.width - symbol.size.width) / 2,
                                                          y: (size.height - symbol.size.height) / 2))
        }.pngData()
    }

    private static let observer = CXCallObserver()
    /// Any call on this phone: cellular, FaceTime, another app's or Chief's.
    static var systemHasCall: Bool { observer.calls.contains { !$0.hasEnded } }

    private static func update(name: String) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: name)
        update.localizedCallerName = name
        update.hasVideo = false
        update.supportsHolding = true
        update.supportsDTMF = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        return update
    }

    func requestStart(_ id: UUID, name: String) async throws {
        let action = CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: name))
        action.contactIdentifier = nil
        try await controller.request(CXTransaction(action: action))
        provider.reportCall(with: id, updated: Self.update(name: name))
    }

    func requestEnd(_ id: UUID) async throws {
        try await controller.request(CXTransaction(action: CXEndCallAction(call: id)))
    }

    func requestMute(_ id: UUID, _ muted: Bool) async throws {
        try await controller.request(CXTransaction(action: CXSetMutedCallAction(call: id, muted: muted)))
    }

    func requestHold(_ id: UUID, _ held: Bool) async throws {
        try await controller.request(CXTransaction(action: CXSetHeldCallAction(call: id, onHold: held)))
    }

    func ring(_ id: UUID, name: String) async throws {
        do {
            try await provider.reportNewIncomingCall(with: id, update: Self.update(name: name))
        } catch {
            log.error("the system would not ring: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    func reportConnecting(_ id: UUID) { provider.reportOutgoingCall(with: id, startedConnectingAt: nil) }
    func reportConnected(_ id: UUID) { provider.reportOutgoingCall(with: id, connectedAt: nil) }

    func reportEnded(_ id: UUID, _ reason: SystemCallEnd) {
        let ended: CXCallEndedReason = switch reason {
        case .remoteEnded: .remoteEnded
        case .failed: .failed
        case .unanswered: .unanswered
        case .answeredElsewhere: .answeredElsewhere
        }
        provider.reportCall(with: id, endedAt: nil, reason: ended)
    }

    private func carryOut(_ action: CXAction, _ request: SystemCallAction) {
        if perform?(request) == true { action.fulfill() } else { action.fail() }
    }
}

// The delegate queues are the main queue (`setDelegate(_:queue:)` above).
extension CallKitCallProvider: @preconcurrency CXCallObserverDelegate {
    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        // One call left, and it is not the one that ended: Chief's, which resumes if it was held.
        guard call.hasEnded, callObserver.calls.filter({ !$0.hasEnded && $0.uuid != call.uuid }).count == 1 else { return }
        othersEnded?()
    }
}

extension CallKitCallProvider: @preconcurrency CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) { didReset?() }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) { carryOut(action, .start(action.callUUID)) }
    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) { carryOut(action, .answer(action.callUUID)) }
    func provider(_ provider: CXProvider, perform action: CXEndCallAction) { carryOut(action, .end(action.callUUID)) }
    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        carryOut(action, .mute(action.callUUID, action.isMuted))
    }
    func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        carryOut(action, .hold(action.callUUID, action.isOnHold))
    }

    /// The system gave up on a start or an answer: the call is over, and the next one may be placed.
    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        guard action is CXStartCallAction || action is CXAnswerCallAction, let call = action as? CXCallAction else { return }
        log.error("the system timed out on a start or an answer")
        _ = perform?(.end(call.callUUID))
        provider.reportCall(with: call.callUUID, endedAt: nil, reason: .failed)
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        log.info("audio session activated")
        audioChanged?(true)
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        log.info("audio session deactivated")
        audioChanged?(false)
    }
}
#endif
