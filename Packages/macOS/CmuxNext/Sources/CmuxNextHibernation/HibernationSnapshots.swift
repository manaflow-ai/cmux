import CmuxNextBridge
package import CmuxNextCompat
package import CmuxNextSettings
package import CoreGraphics

/// Re-exported from ``CmuxNextCompat`` so `CmuxNextHibernation.HibernationSnapshots` callers remain source-compatible.
package typealias HibernationSnapshots = CmuxNextCompat.HibernationSnapshots

extension HibernationSnapshots {
    /// The store's `debug.surfaces` fields.
    package var json: [String: JSONValue] {
        ["snapshots": JSONValue(count), "snapshot_bytes": JSONValue(totalBytes), "snapshot_memory_bytes": JSONValue(memoryBytes),
         "snapshot_evicted": JSONValue(evicted), "snapshot_missing": .object(missing.mapValues { JSONValue($0) })]
    }

    /// `image` as a JPEG at most `PreviewImageCache.maxCompressedPixels` large (same aspect and color space), encoded on a
    /// background task; a PNG when it has transparent pixels, which JPEG would turn black (a page
    /// with a transparent background); nil when ImageIO cannot encode it.
    package nonisolated static func compress(_ image: CGImage, quality: Double = 0.8) async -> Picture? {
        await Task.detached(priority: .userInitiated) { compressed(image, quality: quality) }.value
    }

    package nonisolated static func compressed(_ image: CGImage, quality: Double) -> Picture? {
        PreviewImageCache.compressed(image, quality: quality).map { Picture(data: $0.data, image: $0.image) }
    }
}
