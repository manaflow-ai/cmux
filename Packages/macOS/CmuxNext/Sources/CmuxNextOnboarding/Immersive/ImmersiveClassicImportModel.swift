import Foundation

/// Metadata-only availability of a cmux Classic session or settings to import during onboarding.
public enum ImmersiveClassicImportAvailability: String, Sendable, Equatable {
    case unavailable
    case available
    case alreadyImported
}

/// Outcome of a consented cmux Classic import run started from immersive onboarding.
public enum ImmersiveClassicImportResult: Sendable, Equatable {
    case imported(workspaces: Int, settingsOnly: Bool, notice: String?)
    case classicRunning(notice: String?)
    case alreadyHere
    case nothingSaved
    case failed(String)
}

/// Live UI state of the cmux Classic import row inside Stage 4 (`Import`).
public struct ImmersiveClassicImportState: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case idle
        case checking
        case unavailable
        case available
        case alreadyImported
        case importing
        case done
        case classicRunning
        case failed
    }

    public var phase: Phase
    public var progress: Double
    public var workspaces: Int
    public var settingsOnly: Bool
    public var message: String?
    /// The Import step's row: import Classic's workspaces once onboarding closes (checked by default).
    public var wanted = true

    public init(
        phase: Phase = .idle,
        progress: Double = 0,
        workspaces: Int = 0,
        settingsOnly: Bool = false,
        message: String? = nil
    ) {
        self.phase = phase
        self.progress = progress
        self.workspaces = workspaces
        self.settingsOnly = settingsOnly
        self.message = message
    }
}
