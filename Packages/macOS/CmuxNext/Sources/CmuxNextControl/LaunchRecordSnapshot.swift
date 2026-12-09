public import Foundation

public nonisolated struct LaunchRecordWindowSnapshot: Sendable {
    public var id: String
    public var frame: CGRect
    public var displayID: UInt32
    public var backgroundRGBA: (UInt8, UInt8, UInt8, UInt8)
    public var barRGBA: (UInt8, UInt8, UInt8, UInt8)
    /// The window image's key in the launch image directory, `<build>/<window_id>/<generation>`
    /// (launch record v2, cmux-launch-record); empty when no image is published.
    public var imageKey: String
    public var imagePixelSize: (width: UInt32, height: UInt32)
    public var workspaceID: String
    public var tabIDs: [String]
    /// The display's backing scale, its frame, the system appearance (1 dark) and full screen when
    /// written (launch record v2): stage 0 draws the image only when all still hold
    /// (cmux-launch-shell `plan`). Scale 0 reads as unknown, so no image is drawn.
    public var backingScale: Double = 0
    public var screenFrame: CGRect = .zero
    public var appearance: UInt8 = 0
    public var appearanceFollowsSystem: Bool = true
    public var fullscreen: Bool = false

    public init(id: String, frame: CGRect, displayID: UInt32 = 0, backgroundRGBA: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 255),
                barRGBA: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 255), imageKey: String = "", imagePixelSize: (UInt32, UInt32) = (0, 0),
                workspaceID: String = "", tabIDs: [String] = []) {
        self.id = id; self.frame = frame; self.displayID = displayID
        self.backgroundRGBA = backgroundRGBA; self.barRGBA = barRGBA; self.imageKey = imageKey
        self.imagePixelSize = imagePixelSize; self.workspaceID = workspaceID; self.tabIDs = tabIDs
    }
}

/// What the app saves for the next launch's stage 0: its windows, front first, and the session's socket.
/// It holds no sidebar rows. The record's format still has the list (cmux-launch-record), but no reader reads
/// it (stage 0 plans from the windows: cmux-launch-shell `plan`), and one row per workspace put the record
/// over its 64 KiB bound at about 1,100 workspaces: the encoder then refused every save, and the next launch
/// started from the record of an earlier one. The app writes the list empty, so the record's size follows the
/// windows on screen, not the workspaces listed.
public nonisolated struct LaunchRecordSnapshot: Sendable {
    public var windows: [LaunchRecordWindowSnapshot]
    public var sessionSocketPath: String
    public init(windows: [LaunchRecordWindowSnapshot] = [], sessionSocketPath: String = "") {
        self.windows = windows; self.sessionSocketPath = sessionSocketPath
    }
}

/// The launch record's saves of this launch (`LaunchRecordWriter.saves`): `written` reached the file,
/// `refused` did not (the encoder refused the record, or the file could not be replaced) and left the file of
/// an earlier save. `debug.windows` reports both as `launch_record`, so a check reads a record that stopped
/// saving instead of one log line per save.
public nonisolated struct LaunchRecordSaves: Sendable, Equatable {
    public var written: Int
    public var refused: Int
    public init(written: Int = 0, refused: Int = 0) { self.written = written; self.refused = refused }
    /// The counts by name, as `debug.windows` reports them.
    public var report: [String: Int] { ["written": written, "refused": refused] }
}
