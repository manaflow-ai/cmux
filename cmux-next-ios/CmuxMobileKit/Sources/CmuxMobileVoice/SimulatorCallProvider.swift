#if os(iOS) && DEBUG && targetEnvironment(simulator)
import AVFoundation
public import CmuxMobileRealtime
public import Foundation

/// The iOS Simulator has no phone app: its CallKit accepts a call and ends it at once, because no
/// system screen can host it. There, this grants what the app asks, as the call system on an iPhone
/// does, so every rule and every in-app state runs. It draws nothing: ringing, the Lock Screen and
/// the Dynamic Island exist only on an iPhone. An iPhone build doesn't contain it.
@MainActor
public final class SimulatorCallProvider: SystemCallProvider {
    public static let shared = SimulatorCallProvider()

    /// `-chiefCall.simulatorCallKit YES` runs the Simulator's own CallKit instead, to check whether a
    /// newer Simulator can host a call.
    static var usesCallKit: Bool { UserDefaults.standard.bool(forKey: "chiefCall.simulatorCallKit") }

    public var perform: (@MainActor (SystemCallAction) -> Bool)?
    public var audioChanged: (@MainActor (Bool) -> Void)?
    public var didReset: (@MainActor () -> Void)?
    public var othersEnded: (@MainActor () -> Void)?

    private struct Refused: Error {}
    private var current: UUID?
    private(set) public var isRinging = false

    public func requestStart(_ id: UUID, name: String) async throws {
        guard perform?(.start(id)) == true else { throw Refused() }
        opened(id)
    }

    public func requestEnd(_ id: UUID) async throws {
        guard perform?(.end(id)) == true else { throw Refused() }
        closed(id)
    }

    public func requestMute(_ id: UUID, _ muted: Bool) async throws {
        guard perform?(.mute(id, muted)) == true else { throw Refused() }
    }

    public func requestHold(_ id: UUID, _ held: Bool) async throws {
        guard perform?(.hold(id, held)) == true else { throw Refused() }
        activate(!held)
    }

    public func ring(_ id: UUID, name: String) async throws {
        current = id
        isRinging = true
    }

    public func reportConnecting(_ id: UUID) {}
    public func reportConnected(_ id: UUID) {}
    public func reportEnded(_ id: UUID, _ reason: SystemCallEnd) { closed(id) }

    /// What the person does on an iPhone's incoming call screen.
    public func answer() {
        guard isRinging, let current else { return }
        isRinging = false
        if perform?(.answer(current)) == true { opened(current) } else { closed(current) }
    }

    /// What a second phone call does to this one, and its end. The sound goes and comes back with it.
    public func hold(_ held: Bool) {
        guard let current, perform?(.hold(current, held)) == true else { return }
        activate(!held)
    }

    private func opened(_ id: UUID) {
        current = id
        activate(true)
    }

    private func closed(_ id: UUID) {
        guard current == id else { return }
        current = nil
        isRinging = false
        activate(false)
    }

    private func activate(_ active: Bool) {
        try? AVAudioSession.sharedInstance().setActive(active)
        audioChanged?(active)
    }
}
#endif
