#if os(iOS) && DEBUG
import AVFoundation
import CmuxMobileRealtime
import Foundation
import OSLog
import WebRTC

private let log = Logger(subsystem: "dev.cmux.mobile", category: "chief-call-audio")

/// The audio session of a Chief call the phone's call system runs. The system activates and
/// deactivates it; the app only says what it is for and when WebRTC's audio may run. Activating it
/// here would take the sound from another call and leave the Lock Screen's controls dead.
@MainActor
final class ChiefCallAudio {
    static let shared = ChiefCallAudio()

    private(set) var isSystemCall = false
    private var isActive = false
    private var speaker = SystemCallSpeaker(startedInApp: true)
    private var routeObserver: (any NSObjectProtocol)?
    /// The sound moved on or off the speaker.
    var onSpeakerRoute: (@MainActor (Bool) -> Void)?

    /// Before the call connects, inside the system's start or answer action.
    func begin(startedInApp: Bool) {
        isSystemCall = true
        speaker = SystemCallSpeaker(startedInApp: startedInApp)
        let session = RTCAudioSession.sharedInstance()
        session.useManualAudio = true
        session.isAudioEnabled = isActive
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        let configuration = RTCAudioSessionConfiguration.webRTC()
        configuration.category = AVAudioSession.Category.playAndRecord.rawValue
        configuration.mode = AVAudioSession.Mode.voiceChat.rawValue
        configuration.categoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP]
        do { try session.setConfiguration(configuration) } catch {
            log.error("audio session setup: \(error.localizedDescription, privacy: .public)")
        }
        observeRoute()
    }

    func systemChanged(active: Bool) {
        // A late "taken back" of a call that is over: voice mode may have the audio by now.
        guard active != isActive else { return }
        isActive = active
        let session = RTCAudioSession.sharedInstance()
        if active {
            session.audioSessionDidActivate(AVAudioSession.sharedInstance())
            session.isAudioEnabled = true
            applySpeaker()
        } else {
            session.isAudioEnabled = false
            session.audioSessionDidDeactivate(AVAudioSession.sharedInstance())
        }
    }

    /// The person's tap on Speaker in the app.
    func choose(speaker on: Bool) {
        speaker.chosen = on
        applySpeaker()
    }

    /// The call is over; the next user of WebRTC audio (voice mode) manages its own session.
    func finish() {
        guard isSystemCall else { return }
        isSystemCall = false
        onSpeakerRoute = nil
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        let session = RTCAudioSession.sharedInstance()
        session.isAudioEnabled = false
        if isActive {
            isActive = false
            session.audioSessionDidDeactivate(AVAudioSession.sharedInstance())
        }
        session.useManualAudio = false
    }

    private func applySpeaker() {
        // Before activation there is no route to move; activation applies it.
        guard isActive, isSystemCall else { return }
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        do { try session.overrideOutputAudioPort(speaker.apply(hasHeadset: Self.hasHeadset) ? .speaker : .none) } catch {
            log.error("speaker route: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func observeRoute() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated { ChiefCallAudio.shared.routeChanged(reason) }
        }
    }

    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        guard isSystemCall else { return }
        let isOnSpeaker = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        // AirPods put in, or the system's Audio button: that is the newer choice than the app's Speaker.
        if reason == .newDeviceAvailable { speaker.chosen = nil }
        if reason == .override { speaker.overridden(isOnSpeaker: isOnSpeaker) }
        onSpeakerRoute?(isOnSpeaker)
    }

    /// Something in or on the ears, or a car, takes the call.
    private static var hasHeadset: Bool {
        let session = AVAudioSession.sharedInstance()
        let builtIn: Set<AVAudioSession.Port> = [.builtInReceiver, .builtInSpeaker, .builtInMic]
        return session.currentRoute.outputs.contains { !builtIn.contains($0.portType) }
            || (session.availableInputs ?? []).contains { !builtIn.contains($0.portType) }
    }
}
#endif
