import CmuxMobileModel
import Foundation

/// One path for every way to turn on voice control (Chief's "…" menu, the Action Button, Siri): the
/// signed-in shell installs ``handler``. One asked for before that (a cold launch) waits for it a moment.
@MainActor
public final class VoiceControlLauncher {
    public static let shared = VoiceControlLauncher()

    public var handler: (@MainActor () -> Void)? {
        didSet {
            guard let handler, let asked else { return }
            self.asked = nil
            if ContinuousClock.now - asked < .seconds(20) { handler() }
        }
    }
    private var asked: ContinuousClock.Instant?

    public init() {}

    /// Whether this build shows voice control now (`UnfinishedFeature.voiceControl`, off for v1).
    public var isOffered: Bool { UnfinishedFeature.voiceControl.isEnabled() }

    public func toggle() {
        guard isOffered else { return }
        if let handler { handler() } else { asked = .now }
    }
}
