import CmuxNextCompat
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What the keeper's writer last put in each icon file, and the folders it made, so an icon whose
/// bytes are already there is not written again and a folder is made once. The writer's queue only
/// (the lock keeps it `Sendable`). Not main-actor: it runs on the writer's queue, never the main thread.
nonisolated final class PersistedFavicons: Sendable {
    private nonisolated struct State {
        var digests: [String: SHA256.Digest] = [:]
        var folders: Set<String> = []
    }

    /// Unchanged bytes: the writer keeps the file as it is.
    nonisolated struct Unchanged: Error {}

    private let state = Mutex(State())

    /// The PNG to write to `file`; throws ``Unchanged`` when the file already holds these bytes, or
    /// when the image does not encode or its folder cannot be made.
    func png(of image: CGImage, for file: URL) throws -> Data {
        guard let data = Self.png(image) else { throw Unchanged() }
        let digest = SHA256.hash(data: data)
        let path = file.path
        let folder = file.deletingLastPathComponent().path
        let (unchanged, needsFolder) = state.withLock { ($0.digests[path] == digest, !$0.folders.contains(folder)) }
        if unchanged { throw Unchanged() }
        if needsFolder {
            try FileManager.checked.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        state.withLock { state in
            state.folders.insert(folder)
            state.digests[path] = digest
        }
        return data
    }

    /// The write to `file` failed: its bytes are no longer known to be on disk.
    func forget(_ file: URL) {
        state.withLock { _ = $0.digests.removeValue(forKey: file.path) }
    }

    /// `image` as PNG bytes; nil when it does not encode.
    static func png(_ image: CGImage) -> Data? {
        guard let data = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
