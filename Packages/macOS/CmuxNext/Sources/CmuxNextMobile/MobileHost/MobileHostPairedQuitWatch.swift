import CmuxNextCompat

/// The iPhone host's paired-phones file as a quit deadline sees it, from any thread: the host sets it
/// on the main actor whenever its file changes, and the deadline's end asks it to mark a cut-off save.
public final class MobileHostPairedQuitWatch: Sendable {
    private let file = Mutex<MobileHostPairedDevicesFile?>(nil)

    public init() {}

    public func watch(_ file: MobileHostPairedDevicesFile?) {
        self.file.withLock { $0 = file }
    }

    /// At a quit deadline: the names for the quit's record when a save of the file is cut off
    /// (``MobileHostPairedDevicesFile/markCutOffIfSaving()``): its name, and a note when its marker
    /// could not be written.
    public func markCutOffIfSaving() -> [String] {
        switch file.withLock({ $0 })?.markCutOffIfSaving() ?? .notSaving {
        case .notSaving: []
        case .marked: [MobileHostPairedDevicesFile.fileName]
        case .unmarked: [MobileHostPairedDevicesFile.fileName, Self.unmarkedNote]
        }
    }

    /// Whether the watched file has a save queued or running (the quit deadline then waits for its record).
    public var isSaving: Bool { file.withLock { $0 }?.isSaving ?? false }

    /// The record's note for a cut-off save whose marker was not written.
    public static let unmarkedNote = "paired-devices.cut-off (not written)"
}
