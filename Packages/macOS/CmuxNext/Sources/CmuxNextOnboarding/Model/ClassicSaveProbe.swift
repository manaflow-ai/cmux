import CmuxNextDesign
public import CmuxNextWakeups
public import Foundation

/// Whether classic cmux left a save, read on a background lane from the start of `main`.
public nonisolated struct ClassicSaveProbe: Sendable {
    private let folder: URL
    private let read: LaunchRead<Bool>

    init(folder: URL, on work: BackgroundWork) {
        self.folder = folder
        read = LaunchRead(on: work) { FirstLaunchOnboarding.classicSessionExists(in: folder) }
    }

    /// The lane's answer, or a read right here when the lane has not ended: the first window waits on it either way.
    public var found: Bool { read.value ?? FirstLaunchOnboarding.classicSessionExists(in: folder) }
}

extension FirstLaunchOnboarding {
    /// Starts the read on a launch that may be the first after classic; nil on any other, which never asks.
    public func probeClassicSave(in folder: URL, hasExistingInstall: Bool, on work: BackgroundWork) -> ClassicSaveProbe? {
        returningV2(hasExistingInstall: hasExistingInstall) ? nil : ClassicSaveProbe(folder: folder, on: work)
    }
}
