public import Foundation
import Observation

/// Why a call ended, as the system's call list and Lock Screen say it.
public enum SystemCallEnd: Sendable, Equatable {
    /// Chief hung up (end_call), or the call finished normally.
    case remoteEnded
    /// The connection failed or dropped.
    case failed
    /// It rang and nobody answered.
    case unanswered
    /// What it rang about was dealt with on another device.
    case answeredElsewhere
}

/// What the system asks the app to do: the person used the Lock Screen, the Dynamic Island, a
/// headset button, CarPlay or Siri, or the app's own request came back to be carried out.
public enum SystemCallAction: Sendable, Equatable {
    case start(UUID)
    case answer(UUID)
    case end(UUID)
    case mute(UUID, Bool)
    case hold(UUID, Bool)
}

/// The phone's call system (CallKit on iOS; a fake in tests).
@MainActor
public protocol SystemCallProvider: AnyObject {
    /// Carries out an action; false fails it, and the system shows the call as it was.
    var perform: (@MainActor (SystemCallAction) -> Bool)? { get set }
    /// The system gave the app the audio session (true) or took it back (false).
    var audioChanged: (@MainActor (Bool) -> Void)? { get set }
    /// The system forgot every call: end them, report nothing.
    var didReset: (@MainActor () -> Void)? { get set }
    /// Every other call on the phone ended.
    var othersEnded: (@MainActor () -> Void)? { get set }

    func requestStart(_ id: UUID, name: String) async throws
    func requestEnd(_ id: UUID) async throws
    func requestMute(_ id: UUID, _ muted: Bool) async throws
    func requestHold(_ id: UUID, _ held: Bool) async throws
    /// Rings. Throws when the system won't (a Focus, a blocked caller, no entitlement).
    func ring(_ id: UUID, name: String) async throws
    func reportConnecting(_ id: UUID)
    func reportConnected(_ id: UUID)
    func reportEnded(_ id: UUID, _ reason: SystemCallEnd)
}

/// One Chief call as the phone's call system sees it. The system owns answer, end, mute and hold:
/// a tap in the app asks the system, and the system's answer changes the call, so the Lock Screen,
/// the Dynamic Island, a headset and the app never disagree.
///
/// When the system refuses a request about a running call, the change is made anyway: a person can
/// always hang up and always mute.
@MainActor
@Observable
public final class SystemCallCoordinator {
    public enum Direction: Sendable, Equatable { case outgoing, incoming }
    public enum Stage: Sendable, Equatable { case dialing, ringing, connecting, active }

    public struct Call: Sendable, Equatable {
        public let id: UUID
        public let direction: Direction
        public internal(set) var stage: Stage
        public internal(set) var isHeld = false
        public internal(set) var isMuted = false
    }

    public private(set) var call: Call?

    /// The call may start: open the connection. False fails it (no key, signed out).
    @ObservationIgnored public var onBegin: (@MainActor (Call) -> Bool)?
    /// The person ended (or declined) the call.
    @ObservationIgnored public var onEnd: (@MainActor (Call) -> Void)?
    @ObservationIgnored public var onMute: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onHold: (@MainActor (Bool) -> Void)?
    /// The audio session is the call's (true) or not (false).
    @ObservationIgnored public var onAudio: (@MainActor (Bool) -> Void)?

    @ObservationIgnored private let provider: any SystemCallProvider
    @ObservationIgnored private let ringTimeout: @Sendable () async throws -> Void
    @ObservationIgnored private var ringLimit: Task<Void, Never>?

    /// How long an unanswered call rings.
    public static let ringSeconds = 30

    public init(provider: any SystemCallProvider,
                ringTimeout: @escaping @Sendable () async throws -> Void = {
                    try await Task.sleep(for: .seconds(SystemCallCoordinator.ringSeconds))
                }) {
        self.provider = provider
        self.ringTimeout = ringTimeout
        provider.perform = { [weak self] in self?.carryOut($0) ?? false }
        provider.audioChanged = { [weak self] in self?.onAudio?($0) }
        provider.didReset = { [weak self] in self?.reset() }
        // The system does not always take a call off hold when the one that held it ends.
        provider.othersEnded = { [weak self] in Task { await self?.resume() } }
    }

    /// Places a call. False when one is up already or the system refuses it.
    public func place(name: String) async -> Bool {
        guard call == nil else { return false }
        let id = UUID()
        call = Call(id: id, direction: .outgoing, stage: .dialing)
        do {
            try await provider.requestStart(id, name: name)
            return true
        } catch {
            if call?.id == id { call = nil }
            return false
        }
    }

    /// Rings the phone. False when a call is up already or the system won't ring.
    public func ring(name: String, id: UUID = UUID()) async -> Bool {
        guard call == nil else { return false }
        call = Call(id: id, direction: .incoming, stage: .ringing)
        do {
            try await provider.ring(id, name: name)
        } catch {
            if call?.id == id { call = nil }
            return false
        }
        // Answered or declined while the system was still answering us.
        guard call?.id == id, call?.stage == .ringing else { return true }
        let timeout = ringTimeout
        // task-owner: one bounded wait per ring, cancelled when it is answered, declined or stopped
        ringLimit = Task { [weak self] in
            guard (try? await timeout()) != nil, !Task.isCancelled else { return }
            self?.stopRinging(.unanswered)
        }
        return true
    }

    /// Stops an unanswered ring (nobody answered, or it was dealt with elsewhere).
    /// `id`: only that ring, not a later one.
    public func stopRinging(_ reason: SystemCallEnd, id: UUID? = nil) {
        guard let call, call.stage == .ringing, id == nil || id == call.id else { return }
        clear()
        provider.reportEnded(call.id, reason)
    }

    public func hangUp() async {
        guard let call else { return }
        do { try await provider.requestEnd(call.id) } catch {
            guard self.call?.id == call.id else { return }
            clear()
            onEnd?(call)
            provider.reportEnded(call.id, .remoteEnded)
        }
    }

    public func setMuted(_ muted: Bool) async {
        guard let id = call?.id else { return }
        do { try await provider.requestMute(id, muted) } catch {
            guard call?.id == id else { return }
            call?.isMuted = muted
            onMute?(muted)
        }
    }

    /// Takes the call off hold. When the system refuses, it stays held: another call has the audio.
    public func resume() async {
        guard let call, call.isHeld else { return }
        try? await provider.requestHold(call.id, false)
    }

    /// The connection is up: the system starts its timer.
    public func connected() {
        guard let current = call, current.stage == .connecting else { return }
        call?.stage = .active
        if current.direction == .outgoing { provider.reportConnected(current.id) }
    }

    /// The call ended on its own (Chief hung up, the connection dropped). Nothing after the
    /// person's own hang-up: the system already knows.
    public func ended(failed: Bool) {
        guard let current = call else { return }
        clear()
        provider.reportEnded(current.id, failed ? .failed : .remoteEnded)
    }

    private func carryOut(_ action: SystemCallAction) -> Bool {
        switch action {
        case let .start(id):
            guard call?.id == id, call?.stage == .dialing else { return false }
            return begin()
        case let .answer(id):
            guard call?.id == id, call?.stage == .ringing else { return false }
            return begin()
        case let .end(id):
            guard let current = call, current.id == id else { return false }
            clear()
            onEnd?(current)
            return true
        case let .mute(id, muted):
            guard call?.id == id else { return false }
            call?.isMuted = muted
            onMute?(muted)
            return true
        case let .hold(id, held):
            guard call?.id == id else { return false }
            call?.isHeld = held
            onHold?(held)
            return true
        }
    }

    private func begin() -> Bool {
        ringLimit?.cancel()
        ringLimit = nil
        call?.stage = .connecting
        guard let current = call else { return false }
        guard onBegin?(current) == true else {
            clear()
            provider.reportEnded(current.id, .failed)
            return false
        }
        // onBegin may already have ended it.
        if call?.id == current.id, current.direction == .outgoing { provider.reportConnecting(current.id) }
        return true
    }

    private func reset() {
        guard let current = call else { return }
        clear()
        onEnd?(current)
    }

    private func clear() {
        ringLimit?.cancel()
        ringLimit = nil
        call = nil
    }
}

/// Where a call's sound goes. The speaker is the default only when the phone is held in front of
/// the person and nothing better is connected; AirPods, headphones, a car or a hearing aid keep it.
public struct SystemCallSpeaker: Sendable, Equatable {
    /// The person's own tap on Speaker; nil before one.
    public var chosen: Bool?
    /// The call began in the app (held in front), not at the ear from the Lock Screen.
    public var startedInApp: Bool

    public init(chosen: Bool? = nil, startedInApp: Bool) {
        self.chosen = chosen
        self.startedInApp = startedInApp
    }

    public func usesSpeaker(hasHeadset: Bool) -> Bool {
        chosen ?? (startedInApp && !hasHeadset)
    }

    /// What the app last asked the audio session for.
    private var applied: Bool?

    /// Where to send the sound now, remembered so its own route change isn't read as a choice.
    public mutating func apply(hasHeadset: Bool) -> Bool {
        let speaker = usesSpeaker(hasHeadset: hasHeadset)
        applied = speaker
        return speaker
    }

    /// The route was overridden. Not as the app asked: the person used the system's Audio button,
    /// and that choice lasts as a tap on Speaker does.
    public mutating func overridden(isOnSpeaker: Bool) {
        guard isOnSpeaker != applied else { return }
        chosen = isOnSpeaker
        applied = isOnSpeaker
    }
}
