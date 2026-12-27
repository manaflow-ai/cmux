#if os(iOS)
import CmuxMobileModel
// Apple's `AgeRangeService` is a stateless struct it has not marked Sendable, and its calls are nonisolated.
@preconcurrency import DeclaredAgeRange
import UIKit

/// Apple's Declared Age Range behind ``AgeGate/System``. The only file that calls it.
@MainActor
enum AgeRangeSystem {
    static var live: AgeGate.System {
        AgeGate.System(
            isEligible: {
                // Apple's test for "a law applies to this person" is iOS 26.2. Before it nothing says one does, and
                // California forbids asking where no law requires it.
                guard #available(iOS 26.2, *) else { return false }
                return try await AgeRangeService.shared.isEligibleForAgeFeatures
            },
            request: { gate in
                guard #available(iOS 26.2, *), let presenter else { throw CancellationError() }
                do {
                    return switch try await AgeRangeService.shared.requestAgeRange(ageGates: gate, in: presenter) {
                    case let .sharing(range): .shared(lowerBound: range.lowerBound, upperBound: range.upperBound)
                    case .declinedSharing: .declined
                    @unknown default: .declined
                    }
                } catch let error as AgeRangeService.Error where isRefusal(error) {
                    return .declined
                }
            }
        )
    }

    /// Errors that are the person's own no: iOS throws `notAvailable` when they decide not to share, and
    /// `declinedOnboarding` when they close its setup. The rest (network, no Apple Account) are no answer.
    @available(iOS 26.0, *)
    static func isRefusal(_ error: AgeRangeService.Error) -> Bool {
        if #available(iOS 27.0, *), error == .declinedOnboarding { return true }
        return error == .notAvailable
    }

    /// The front-most screen of the app's own window (not the app lock's, which sits above it).
    private static var presenter: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive }
        var top = scene?.windows.first { $0.windowLevel == .normal && !$0.isHidden }?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    #if DEBUG
    /// What `devswitch.age.signal` picks: iOS itself, or a stand-in answer, so every state can be seen on a build
    /// whose profile has no Declared Age Range capability (every hand-installed one).
    static func picked(_ value: String = DevSwitch.ageSignal.current()) -> AgeGate.System {
        func answering(_ answer: AgeGate.Answer) -> AgeGate.System {
            AgeGate.System(isEligible: { true }, request: { _ in answer })
        }
        return switch value {
        case "not-eligible": AgeGate.System(isEligible: { false }, request: { _ in .declined })
        case "under-13": answering(.shared(lowerBound: nil, upperBound: 13))
        case "13-15": answering(.shared(lowerBound: 13, upperBound: 16))
        case "16-17": answering(.shared(lowerBound: 16, upperBound: 18))
        case "18-plus": answering(.shared(lowerBound: 18, upperBound: nil))
        case "declined": answering(.declined)
        case "unknown": answering(.shared(lowerBound: nil, upperBound: nil))
        case "error": AgeGate.System(isEligible: { true }, request: { _ in throw CancellationError() })
        default: live
        }
    }

    /// Stand-in answers are never stored.
    static func pickedStore(_ value: String = DevSwitch.ageSignal.current()) -> AgeGateStore {
        value == DevSwitch.ageSignal.defaultValue ? .standard : AgeGateStore(url: nil)
    }
    #endif

    static func makeGate() -> AgeGate {
        #if DEBUG
        AgeGate(system: picked(), store: pickedStore())
        #else
        AgeGate(system: live, store: .standard)
        #endif
    }
}
#endif
