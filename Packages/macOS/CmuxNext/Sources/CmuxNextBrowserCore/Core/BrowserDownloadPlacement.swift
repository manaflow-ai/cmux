public import Foundation
import CmuxNextCompat

/// The Downloads names that running downloads of both engines hold, so two
/// downloads that start together never pick the same name. A name is held
/// from `BrowserDownloadPolicy.place` until its download ends. The shared
/// reservations also record each temporary file (`BrowserDownloadTempFiles`)
/// so the next launch can delete what a crash left.
public final class BrowserDownloadReservations {
    public static let shared = BrowserDownloadReservations(tempFiles: .shared)
    private var paths: Set<String> = []
    /// Records each running download's temporary file (nil: no record).
    package let tempFiles: BrowserDownloadTempFiles?

    public init(tempFiles: BrowserDownloadTempFiles? = nil) {
        self.tempFiles = tempFiles
    }

    package func contains(_ url: URL) -> Bool { paths.contains(Self.key(url)) }
    package func insert(_ url: URL) { paths.insert(Self.key(url)) }
    package func remove(_ url: URL) { paths.remove(Self.key(url)) }

    /// The names held now, for a look off the main thread (`BrowserDownloadPolicy.firstFreeURL`).
    package var heldPaths: Set<String> { paths }

    package nonisolated static func key(_ url: URL) -> String { url.standardizedFileURL.path(percentEncoded: false) }
}

/// Where one download of either engine is written while it runs, a
/// temporary file in a staging folder of its own on the file's volume
/// (`stagingFolder`), and where it lands when it completes
/// (`finish`). A Downloads name lands with an exclusive rename: a file that
/// appeared there meanwhile, even a dangling symlink, is never written over,
/// and the download takes the next free name. A file the person confirmed
/// in a save panel is replaced only by a complete download, so a failed one
/// keeps the old file. Failure and cancel delete the temporary file
/// (`discard`). The temporary file is in the reservations' record
/// (`BrowserDownloadTempFiles`) from start to `discard`.
public final class BrowserDownloadPlacement {
    /// The engine writes here (Chromium adds `.crdownload` while it runs).
    public let temporaryURL: URL
    /// The file the download becomes; it can still move to the next free
    /// name when `finish` finds the name taken.
    public private(set) var finalURL: URL
    /// A save panel's file (replace it), or nil for a Downloads name.
    private let chosen: URL?
    /// The Downloads name the page suggested (after sanitizing), for the
    /// next free name.
    private let landingName: String
    private let reservations: BrowserDownloadReservations
    /// The folder `stagingFolder` made for this download's temporary file
    /// (removed when it settles), or nil: the file is a sibling.
    private let staging: URL?
    private var settled = false

    package init(finalURL: URL, chosen: URL?, reservations: BrowserDownloadReservations, staging: URL? = nil) {
        self.finalURL = finalURL
        self.chosen = chosen
        landingName = finalURL.lastPathComponent
        self.reservations = reservations
        self.staging = staging
        temporaryURL = Self.temporaryFile(for: finalURL, in: staging ?? finalURL.deletingLastPathComponent())
        reservations.insert(finalURL)
        reservations.tempFiles?.add(temporaryURL)
    }

    /// Moves the complete temporary file into place; returns where it
    /// landed. Throws (and deletes the temporary file) when it cannot land
    /// without overwriting a file the person did not choose.
    public func finish() throws -> URL {
        guard !settled else { return finalURL }
        defer { discard() }
        if let chosen {
            if DownloadDestination.entryExists(chosen) {
                _ = try FileManager.default.replaceItemAt(chosen, withItemAt: temporaryURL)
            } else {
                try Self.moveExclusively(temporaryURL, to: chosen)
            }
            return chosen
        }
        let directory = finalURL.deletingLastPathComponent()
        let name = landingName
        // Each failed attempt found a new file in the way; give up (never
        // overwrite) after as many attempts as names `uniqueURL` tries.
        for _ in 0..<DownloadDestination.collisionLimit {
            do {
                try Self.moveExclusively(temporaryURL, to: finalURL)
                return finalURL
            } catch let error as POSIXError where error.code == .EEXIST {
                // Taken since the download started: the next free name.
                let reservations = reservations
                guard let next = DownloadDestination.uniqueURL(in: directory, suggestedFilename: name, exists: {
                    DownloadDestination.entryExists($0) || reservations.contains($0)
                }) else { throw error }
                reservations.remove(finalURL)
                finalURL = next
                reservations.insert(next)
            }
        }
        throw POSIXError(.EEXIST)
    }

    /// The download failed or was cancelled (or has landed): deletes the
    /// temporary file and frees the name.
    public func discard() {
        guard !settled else { return }
        settled = true
        reservations.remove(finalURL)
        for url in [temporaryURL, temporaryURL.appendingPathExtension("crdownload")] {
            try? FileManager.default.removeItem(at: url)
        }
        reservations.tempFiles?.remove(temporaryURL)
        // Only the folder `stagingFolder` made, and only when empty (rmdir).
        if let staging { rmdir(staging.path(percentEncoded: false)) }
    }

    /// A new folder for one download's temporary file, on the same volume
    /// as `directory` (the landing rename stays a rename) and outside it:
    /// the engine writes there, never in Downloads. nil when macOS gives
    /// none (the temporary file is then a sibling, as before).
    ///
    /// WebKit issues the download's sandbox extension for the file
    /// `decideDestinationUsing` answers, on the main thread; for a file in
    /// a folder macOS protects (Downloads) that call waited on Files and
    /// Folders and froze the app, every tab and the control socket (seen on
    /// a fleet Mac with the write probe already passed). A file in the
    /// app's own temporary folder asks nothing. Runs off the main thread.
    public nonisolated static func stagingFolder(for directory: URL) -> URL? {
        try? FileManager.checked.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                     appropriateFor: directory, create: true)
    }

    /// `renamex_np(RENAME_EXCL)`: fails with EEXIST when anything (a file,
    /// a dangling symlink) is at `destination`; never follows or replaces it.
    package static func moveExclusively(_ source: URL, to destination: URL) throws {
        let result = renamex_np(source.path(percentEncoded: false), destination.path(percentEncoded: false), UInt32(RENAME_EXCL))
        if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// `<name>.<8 hex>.cmuxdownload` in `folder`, short enough for
    /// Chromium's `.crdownload` on top.
    package static func temporaryFile(for file: URL, in folder: URL) -> URL {
        let tag = UUID().uuidString.prefix(8).lowercased()
        let suffix = ".\(tag).cmuxdownload"
        let room = DownloadDestination.maxNameBytes - DownloadDestination.fileSystemBytes(suffix + ".crdownload")
        let name = DownloadDestination.capped(file.lastPathComponent, bytes: room) + suffix
        return folder.appending(path: name, directoryHint: .notDirectory)
    }
}
