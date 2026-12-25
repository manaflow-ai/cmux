public import CmuxUpdater
import Foundation

/// A value snapshot of the updater for the control socket and tests.
nonisolated public struct UpdaterStatus: Sendable, Equatable {
    public var track: UpdateTrack
    public var bundleIdentifier: String?
    public var version: String
    public var build: String
    public var minimumSystemVersion: SystemVersion?
    public var system: SystemVersion
    public var feedURL: String
    /// Nil when Sparkle runs; else why it does not.
    public var sparkleDisabledReason: UpdateDisabledReason?
    /// Sparkle's `SUEnableAutomaticChecks` (the legacy app's setting).
    public var automaticChecks: Bool
    /// Whether a found update downloads and installs by itself now: `updates.downloadAutomatically`
    /// as applied (``UpdaterService/applyDownloadPolicy()``), never Sparkle's `SUAutomaticallyUpdate`.
    public var automaticDownloads: Bool
    /// ``UpdatePhase`` of the Sparkle flow; `idle` when Sparkle is off.
    public var phase: UpdatePhase
    /// Sparkle's `installing` also covers a download waiting for Restart to Update.
    /// Keep that wire phase for existing scripts and report the actual install separately.
    public var installState: UpdateInstallStatus.State?
    /// Version of an update Sparkle found in the background, if any.
    public var detectedVersion: String?
    public var probing: Bool
    public var lastProbe: UpdateProbeResult?
    public var lastProbeError: String?
    public var channelSwitchTarget: AppChannelSwitchTarget?
    /// The test feed in use ("Use Test Update Feed"), or nil.
    public var testFeedURL: String? = nil
    /// The release ring followed (`updates.channel`).
    public var ring: UpdateRing = .nightly
    /// The notice card's update status (``UpdaterService/card``), or nil.
    public var card: UpdateCard? = nil
    /// The card as shown: with a found update's version, date and changelog
    /// lines (``UpdaterService/cardPresentation``), or nil.
    public var cardPresentation: UpdateCardPresentation? = nil
    /// The footer pill's label ("Update Ready" for a staged update), or nil
    /// when it does not show.
    public var badge: String? = nil
    /// The automatic install the moment holds: why, since when, and whether it outlived its bound
    /// (``UpdaterService/relaunchHold``), or nil.
    public var relaunchHold: UpdateRelaunchHoldState?
}

/// The Sparkle flow's phase as a stable name for scripts.
nonisolated public enum UpdatePhase: String, Sendable, Codable {
    case idle
    case permissionRequest = "permission_request"
    case preparingCheck = "preparing_check"
    case checking
    case updateAvailable = "update_available"
    case notFound = "not_found"
    case error
    case startingDownload = "starting_download"
    case downloading
    case extracting
    case installing

    @MainActor
    public init(_ state: UpdateState) {
        switch state {
        case .idle: self = .idle
        case .permissionRequest: self = .permissionRequest
        case .preparingCheck: self = .preparingCheck
        case .checking: self = .checking
        case .updateAvailable: self = .updateAvailable
        case .notFound: self = .notFound
        case .error: self = .error
        case .startingDownload: self = .startingDownload
        case .downloading: self = .downloading
        case .extracting: self = .extracting
        case .installing: self = .installing
        }
    }
}
