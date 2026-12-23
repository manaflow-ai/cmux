#if os(iOS)
public import Foundation
public import Photos
import UIKit
import UniformTypeIdentifiers

/// The phone's photo library, for the "Send photo?" chip. Without full or limited access it answers
/// nothing and never touches the library, since a fetch or an observer there would ask for access.
///
/// Its reads are nonisolated and async, so they run off the main thread (opening the library costs a
/// main thread tens of milliseconds, `LazyPhotosPicker`).
public final class SystemRecentPhotoLibrary: NSObject, RecentPhotoLibrary, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    /// Guards `listeners` and `observes`.
    private let lock = NSLock()
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var observes = false

    private static var allowed: Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited: true
        default: false
        }
    }

    public func newest(since date: Date) async -> RecentPhoto? {
        guard Self.allowed else { return nil }
        observeLibrary()
        let options = PHFetchOptions()
        // Screenshots are images too (`mediaSubtypes` marks them). The person's own library only: a
        // photo somebody added to a shared album was not just taken here.
        options.includeAssetSourceTypes = .typeUserLibrary
        options.predicate = NSPredicate(format: "mediaType == %d AND creationDate > %@", PHAssetMediaType.image.rawValue, date as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1
        guard let asset = PHAsset.fetchAssets(with: options).firstObject, let created = asset.creationDate else { return nil }
        return RecentPhoto(id: asset.localIdentifier, createdAt: created, isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot))
    }

    public func thumbnail(for id: String) async -> RecentPhotoThumbnail? {
        guard let asset = Self.asset(id) else { return nil }
        let options = PHImageRequestOptions()
        // One callback, and nothing fetched from iCloud for a picture nobody asked for.
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        let side = 3 * RecentPhotoChipMetrics.thumbnail
        let image: UIImage? = await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side, height: side),
                                                  contentMode: .aspectFill, options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
        return image?.cgImage.map(RecentPhotoThumbnail.init(image:))
    }

    public func imageData(for id: String) async -> Data? {
        guard let asset = Self.asset(id) else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let (data, type): (Data?, String?) = await withCheckedContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, type, _, _ in
                continuation.resume(returning: (data, type))
            }
        }
        guard let data else { return nil }
        // PNG and JPEG go as they are; the camera's HEIC and the rest as JPEG, which every reader takes.
        if let type = type.flatMap({ UTType($0) }), type.conforms(to: .png) || type.conforms(to: .jpeg) { return data }
        return UIImage(data: data)?.jpegData(compressionQuality: 0.92)
    }

    private static func asset(_ id: String) -> PHAsset? {
        guard allowed else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    // MARK: Changes

    public func changes() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let first = lock.withLock {
            listeners[id] = continuation
            return listeners.count == 1
        }
        if first {
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(changed), name: UIApplication.userDidTakeScreenshotNotification, object: nil)
            center.addObserver(self, selector: #selector(changed), name: UIApplication.didBecomeActiveNotification, object: nil)
        }
        continuation.onTermination = { [weak self] _ in self?.stop(id) }
        return stream
    }

    private func stop(_ id: UUID) {
        let (last, observed) = lock.withLock {
            listeners[id] = nil
            guard listeners.isEmpty else { return (false, false) }
            defer { observes = false }
            return (true, observes)
        }
        guard last else { return }
        NotificationCenter.default.removeObserver(self)
        if observed { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    /// Only once access is given: access can also come later, while a composer is open.
    private func observeLibrary() {
        let start = lock.withLock {
            guard !observes, !listeners.isEmpty else { return false }
            observes = true
            return true
        }
        if start { PHPhotoLibrary.shared().register(self) }
    }

    /// A screenshot reaches the library a moment after its notification: the library's own change
    /// then looks again.
    @objc private func changed() {
        for listener in lock.withLock({ Array(listeners.values) }) { listener.yield() }
    }

    public func photoLibraryDidChange(_ changeInstance: PHChange) { changed() }
}

extension RecentPhotoMonitor {
    /// The one every composer shares.
    public static let shared: RecentPhotoMonitor = {
        #if DEBUG
        if let demo = DemoRecentPhotoLibrary.fromEnvironment() {
            let defaults = UserDefaults(suiteName: "recent-photo-demo") ?? .standard
            defaults.removePersistentDomain(forName: "recent-photo-demo")
            return RecentPhotoMonitor(library: demo, ledger: RecentPhotoLedger(defaults: defaults))
        }
        #endif
        return RecentPhotoMonitor(library: SystemRecentPhotoLibrary())
    }()
}
#endif
