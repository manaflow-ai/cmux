import Foundation
import Observation

/// Narrow seam shared by `ImmersiveOnboardingAppAdapter` and `ImmersiveOnboardingHost` for Stage 4 cmux Classic import.
@MainActor
public protocol ImmersiveClassicImportCapable: AnyObject {
    /// Metadata-only check for cmux Classic workspaces or settings available to import (never reads Classic files).
    func probeClassicImport() async -> ImmersiveClassicImportAvailability
    /// Runs the consented cmux Classic import (workspaces, groups, settings, chats) with 0...1 progress updates.
    func runClassicImport(progress: @escaping @MainActor (Double) -> Void) async -> ImmersiveClassicImportResult
    /// Keeps what the welcome screen asked for, to run once onboarding closed and the person's settings are back.
    func requestAfterOnboarding(_ intent: ImmersiveExitIntent)
}

@MainActor
public extension ImmersiveClassicImportCapable {
    func probeClassicImport() async -> ImmersiveClassicImportAvailability { .unavailable }
    func runClassicImport(progress: @escaping @MainActor (Double) -> Void) async -> ImmersiveClassicImportResult { .nothingSaved }
    func requestAfterOnboarding(_ intent: ImmersiveExitIntent) {}
}

/// What the welcome screen's shortcuts out of onboarding ask the app to do once it closed.
public enum ImmersiveExitIntent: String, Sendable, Equatable {
    /// Import from Classic: the app's own cmux Classic import (its preview, the import, its toast).
    case importClassic
    /// Use as Terminal: Terminal First (`newTab.template` terminal) and a terminal tab in the window.
    case terminal
}

/// Wire payload for `ImmersivePagePayload.classicImport`.
nonisolated struct ImmersiveClassicImportPayload: Encodable, Equatable, Sendable {
    var phase: String
    var progress: Double
    var workspaces: Int
    var settingsOnly: Bool
    var message: String?

    @MainActor
    init(_ state: ImmersiveClassicImportState) {
        self.phase = state.phase.rawValue
        self.progress = state.progress
        self.workspaces = state.workspaces
        self.settingsOnly = state.settingsOnly
        self.message = state.message
    }
}

/// Owns the async probe/import tasks and observable state for Stage 4 (`Import`) cmux Classic import.
@MainActor
@Observable
final class ImmersiveClassicImportRunner {
    var state = ImmersiveClassicImportState()

    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var importTask: Task<Void, Never>?

    func cancel() {
        probeTask?.cancel()
        probeTask = nil
        importTask?.cancel()
        importTask = nil
    }

    func probeIfNeeded(host: (any ImmersiveOnboardingHost)?) {
        switch state.phase {
        case .importing, .done, .classicRunning, .failed:
            return
        case .idle:
            state.phase = .checking
        case .checking, .unavailable, .available, .alreadyImported:
            break
        }
        probeTask?.cancel()
        probeTask = Task { [weak self, weak host] in
            guard let self, let host else {
                self?.state.phase = .unavailable
                return
            }
            let availability = await host.probeClassicImport()
            guard !Task.isCancelled else { return }
            guard self.state.phase != .importing, self.state.phase != .done else { return }
            switch availability {
            case .unavailable:
                self.state.phase = .unavailable
            case .available:
                self.state.phase = .available
            case .alreadyImported:
                self.state.phase = .alreadyImported
            }
        }
    }

    func start(host: (any ImmersiveOnboardingHost)?, sound: OnboardingSoundEngine) {
        switch state.phase {
        case .importing, .done, .alreadyImported:
            return
        case .idle, .checking, .unavailable, .available, .classicRunning, .failed:
            break
        }
        probeTask?.cancel()
        probeTask = nil
        state = ImmersiveClassicImportState(phase: .importing, progress: 0)
        sound.play(.interact)
        importTask?.cancel()
        importTask = Task { [weak self, weak host] in
            guard let self, let host else {
                self?.state = ImmersiveClassicImportState(phase: .unavailable)
                return
            }
            let result = await host.runClassicImport { [weak self] fraction in
                guard let self, self.state.phase == .importing else { return }
                self.state.progress = max(0, min(1, fraction))
            }
            guard !Task.isCancelled else { return }
            switch result {
            case .imported(let workspaces, let settingsOnly, let notice):
                self.state = ImmersiveClassicImportState(
                    phase: .done,
                    progress: 1,
                    workspaces: workspaces,
                    settingsOnly: settingsOnly,
                    message: notice
                )
                sound.play(.granted)
            case .alreadyHere:
                self.state = ImmersiveClassicImportState(phase: .alreadyImported, progress: 1)
                sound.play(.granted)
            case .classicRunning(let notice):
                self.state = ImmersiveClassicImportState(phase: .classicRunning, progress: 0, message: notice)
                sound.play(.nudge)
            case .nothingSaved:
                self.state = ImmersiveClassicImportState(phase: .unavailable, progress: 0)
            case .failed(let reason):
                self.state = ImmersiveClassicImportState(phase: .failed, progress: 0, message: reason)
                sound.play(.nudge)
            }
        }
    }
}
