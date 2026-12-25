#if canImport(UIKit)
import AVFoundation
import CmuxConversationCore
import Photos
import UIKit
import UniformTypeIdentifiers

/// A picked video made ready to send, as the Mac's Home prepares one (CmuxHomeCore
/// `AttachmentMedia`): its video and audio tracks copied without re-encoding into a movie that keeps
/// no location, its length, display size and a JPEG poster of its first frame. A video over the
/// owner's 100 MB is made again at 720p; one still over it is refused
/// (``ConversationVideoPolicy``). Nothing here touches the main actor: the caller shows progress.
enum ConversationVideoImport {
    #if DEBUG
    /// DEBUG, the `cmux-mobile-video-hold-preparing` launch argument: a picked video stays preparing until
    /// its card is removed, its ring ticking as a long recording's does (20 ticks a second, to 95%), so a
    /// UI test can type while the card's ring redraws (a reported bug: typing beside a 13 s recording
    /// still preparing).
    static func holdPreparingIfAsked(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard UserDefaults.standard.bool(forKey: "cmux-mobile-video-hold-preparing") else { return }
        var tick = 0
        while true {
            try Task.checkCancellation()
            progress(Double(tick % 96) / 100)
            tick += 1
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
    #endif

    /// Why a picked video cannot be attached, in the alert's words.
    enum Failure: Error, Equatable, Sendable {
        /// Over 100 MB even at 720p.
        case tooLarge
        /// Photos or AVFoundation could not read it (an iCloud video offline, a damaged file).
        case unreadable

        var title: String {
            switch self {
            case .tooLarge: ConversationVideoStrings.tooLargeTitle
            case .unreadable: ConversationVideoStrings.unreadableTitle
            }
        }

        var message: String {
            switch self {
            case .tooLarge: ConversationVideoStrings.tooLargeMessage
            case .unreadable: ConversationVideoStrings.unreadableMessage
            }
        }
    }

    /// The share of the progress ring reading a video from Photos takes (an iCloud download); the
    /// copy or the 720p encode fills the rest.
    static let photosShare = 0.3

    /// The Photos video `assetID` (the drawer's or the full picker's), downloaded from iCloud when it
    /// has to be. `progress` (0...1) is called on any thread.
    static func prepare(assetID: String, progress: @escaping @Sendable (Double) -> Void) async throws -> ConversationPendingFile {
        #if DEBUG
        try await holdPreparingIfAsked(progress: progress)
        #endif
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
              asset.mediaType == .video else { throw Failure.unreadable }
        let name = originalName(of: asset)
        // An iCloud download that fails (a network blip) is retried on its own while the card's ring
        // shows; a video Photos cannot read is refused at once.
        let source: Box<AVAsset>
        do {
            source = try await ConversationRetry.run(retrying: { $0 is CloudDownloadFailed }) {
                try await requestAVAsset(asset) { progress(photosShare * $0) }
            }
        } catch is CloudDownloadFailed {
            throw Failure.unreadable
        }
        let bytes = (source.value as? AVURLAsset).flatMap { fileSize($0.url) }
        return try await prepare(source.value, name: name, sourceBytes: bytes) { progress(photosShare + (1 - photosShare) * $0) }
    }

    /// A movie file (Files, or a picker's file copy), opened in its security scope.
    static func prepare(fileURL url: URL, name: String? = nil, progress: @escaping @Sendable (Double) -> Void) async throws -> ConversationPendingFile {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try await prepare(AVURLAsset(url: url), name: name ?? url.lastPathComponent, sourceBytes: fileSize(url), progress: progress)
    }

    /// A video the system photo picker handed over without library access (New Message's picker):
    /// its movie copied out before the picker deletes it, then prepared as a file.
    static func prepare(picked: PickedVideo, progress: @escaping @Sendable (Double) -> Void) async throws -> ConversationPendingFile {
        let copy = try await copyMovie(from: picked.provider)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        return try await prepare(fileURL: copy, progress: progress)
    }

    /// A picker result that is a video (a movie and no picture: a Live Photo is a picture).
    struct PickedVideo: @unchecked Sendable {
        let provider: NSItemProvider

        init?(_ provider: NSItemProvider) {
            guard provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier),
                  !provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return nil }
            self.provider = provider
        }
    }

    private static func copyMovie(from provider: NSItemProvider) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-conversation-videos", isDirectory: true)
            .appendingPathComponent("picked-\(UUID().uuidString)", isDirectory: true)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                // The picker deletes its file when this returns: copy it first.
                guard let url else { return continuation.resume(throwing: Failure.unreadable) }
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let copy = folder.appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.copyItem(at: url, to: copy)
                    continuation.resume(returning: copy)
                } catch {
                    continuation.resume(throwing: Failure.unreadable)
                }
            }
        }
    }

    /// The name Photos keeps for the video (`IMG_0042.MOV`), or "Video.mov".
    static func originalName(of asset: PHAsset) -> String {
        let resources = PHAssetResource.assetResources(for: asset)
        let resource = resources.first { $0.type == .video } ?? resources.first { $0.type == .fullSizeVideo }
        return resource?.originalFilename ?? "Video.mov"
    }

    // MARK: Preparing

    private static func prepare(_ asset: AVAsset, name: String, sourceBytes: Int64?,
                                progress: @escaping @Sendable (Double) -> Void) async throws -> ConversationPendingFile {
        let composition: AVMutableComposition
        let metadata: [AVMetadataItem]
        do {
            composition = try await essentialTracks(of: asset)
            metadata = ((try? await asset.load(.metadata)) ?? []).filter { !isLocation($0) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.unreadable
        }
        var compressedEstimate: Int64?
        if let sourceBytes, !ConversationVideoPolicy.accepts(byteCount: sourceBytes) {
            compressedEstimate = await estimate(composition, preset: AVAssetExportPreset1280x720)
        }
        let steps: [ConversationVideoPolicy.Plan] = switch ConversationVideoPolicy.plan(originalBytes: sourceBytes, compressedEstimate: compressedEstimate) {
        // A copy that comes out over the limit is made again at 720p.
        case .original: [.original, .compressed]
        case .compressed: [.compressed]
        case .tooLarge: []
        }
        guard !steps.isEmpty else { throw Failure.tooLarge }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-conversation-videos", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let base = (name as NSString).deletingPathExtension.isEmpty ? "Video" : (name as NSString).deletingPathExtension
        let keepsMP4 = ["mp4", "m4v"].contains((name as NSString).pathExtension.lowercased())
        for (index, step) in steps.enumerated() {
            let last = index == steps.count - 1
            // As picked: the container it came in (QuickTime for the camera's); 720p: MP4 (H.264).
            let (preset, fileType, fileExtension): (String, AVFileType, String) = step == .compressed
                ? (AVAssetExportPreset1280x720, .mp4, "mp4")
                : (AVAssetExportPresetPassthrough, keepsMP4 ? .mp4 : .mov, keepsMP4 ? "mp4" : "mov")
            let output = folder.appendingPathComponent("\(base)-\(index).\(fileExtension)")
            do {
                try await export(composition, preset: preset, fileType: fileType, metadata: metadata, to: output, progress: progress)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if last { throw Failure.unreadable }
                continue
            }
            guard let bytes = fileSize(output), ConversationVideoPolicy.accepts(byteCount: bytes) else {
                try? FileManager.default.removeItem(at: output)
                if last { throw Failure.tooLarge }
                continue
            }
            guard let data = try? Data(contentsOf: output) else { throw Failure.unreadable }
            let video = await describe(AVURLAsset(url: output))
            let sentName = "\(base).\(fileExtension)"
            let info = ConversationFileInfo(name: sentName, mimeType: ConversationVideoPolicy.mimeType(forExtension: fileExtension),
                                            byteCount: Int64(data.count))
            progress(1)
            return ConversationPendingFile(data: data, info: info, video: video)
        }
        throw Failure.tooLarge
    }

    /// The movie's video and audio tracks alone, each with its transform: the timed metadata, text
    /// and subtitle tracks that can carry positions stay behind (the Mac's `movieWithoutLocation`).
    private static func essentialTracks(of asset: AVAsset) async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        var hasVideo = false
        for track in try await asset.load(.tracks) where track.mediaType == .video || track.mediaType == .audio {
            let (range, transform) = try await track.load(.timeRange, .preferredTransform)
            guard let copy = composition.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw Failure.unreadable
            }
            try copy.insertTimeRange(range, of: track, at: range.start)
            copy.preferredTransform = transform
            if track.mediaType == .video { hasVideo = true }
        }
        guard hasVideo else { throw Failure.unreadable }
        return composition
    }

    /// The asset metadata that is a place (the camera's ISO 6709 location, `udta/loci`).
    static func isLocation(_ item: AVMetadataItem) -> Bool {
        if item.commonKey == .commonKeyLocation { return true }
        guard let raw = item.identifier?.rawValue else { return false }
        return raw.hasPrefix("mdta/com.apple.quicktime.location.") || raw == AVMetadataIdentifier.commonIdentifierLocation.rawValue
            || raw == AVMetadataIdentifier.quickTimeUserDataLocationISO6709.rawValue || raw == "udta/loci"
    }

    /// An export's estimated size, nil when AVFoundation cannot say.
    private static func estimate(_ asset: AVAsset, preset: String) async -> Int64? {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { return nil }
        session.outputFileType = .mp4
        let bytes: Int64
        if #available(iOS 18.0, *) {
            bytes = (try? await session.estimatedOutputFileLengthInBytes) ?? 0
        } else {
            bytes = await withCheckedContinuation { continuation in
                session.estimateOutputFileLength { length, _ in continuation.resume(returning: length) }
            }
        }
        return bytes > 0 ? bytes : nil
    }

    private static func export(_ asset: AVAsset, preset: String, fileType: AVFileType, metadata: [AVMetadataItem], to output: URL,
                               progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { throw Failure.unreadable }
        session.metadata = metadata
        session.metadataItemFilter = .forSharing()
        session.shouldOptimizeForNetworkUse = true
        let box = Box(session)
        if #available(iOS 18.0, *) {
            let watcher = Task {
                for await state in box.value.states(updateInterval: 0.1) {
                    if case let .exporting(current) = state { progress(current.fractionCompleted) }
                }
            }
            defer { watcher.cancel() }
            // Cancelling the task cancels the export.
            try await session.export(to: output, as: fileType)
        } else {
            session.outputURL = output
            session.outputFileType = fileType
            // The ring follows the session's own progress (iOS 17 has no state stream).
            let watcher = Task {
                while !Task.isCancelled {
                    progress(Double(box.value.progress))
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            defer { watcher.cancel() }
            await withTaskCancellationHandler {
                await box.value.export()
            } onCancel: {
                box.value.cancelExport()
            }
            try Task.checkCancellation()
            guard box.value.status == .completed else { throw Failure.unreadable }
        }
    }

    /// A sent video's length, display size and poster: its first frame, at most 1280 px on its long
    /// side, as JPEG within the owner's 2 MB (the Mac's `inspectMovie`). A poster that cannot be made
    /// is left out; the video still sends.
    static func describe(_ asset: AVAsset) async -> ConversationVideoInfo {
        var info = ConversationVideoInfo(durationMs: 0, width: 0, height: 0)
        if let duration = try? await asset.load(.duration), duration.isNumeric {
            info.durationMs = ConversationVideoInfo.durationMs(seconds: duration.seconds)
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let loaded = try? await track.load(.naturalSize, .preferredTransform) {
            let display = CGRect(origin: .zero, size: loaded.0).applying(loaded.1)
            info.width = Int(abs(display.width).rounded())
            info.height = Int(abs(display.height).rounded())
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let side = CGFloat(ConversationVideoPolicy.posterMaxPixel)
        generator.maximumSize = CGSize(width: side, height: side)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 2)
        if let frame = try? await generator.image(at: .zero).image {
            info.poster = posterJPEG(UIImage(cgImage: frame))
        }
        return info
    }

    /// `image` as JPEG within ``ConversationVideoPolicy/posterMaxBytes``, at the first quality that fits.
    static func posterJPEG(_ image: UIImage) -> Data? {
        for quality in [0.85, 0.7, 0.5, 0.3] as [CGFloat] {
            if let data = image.jpegData(compressionQuality: quality), data.count <= ConversationVideoPolicy.posterMaxBytes { return data }
        }
        return nil
    }

    // MARK: Photos

    /// The video's movie from Photos (its current edit), downloading it from iCloud when needed.
    private static func requestAVAsset(_ asset: PHAsset, progress: @escaping @Sendable (Double) -> Void) async throws -> Box<AVAsset> {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        options.progressHandler = { value, _, _, _ in progress(value) }
        let request = RequestBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Box<AVAsset>, any Error>) in
                let id = PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, info in
                    if let avAsset {
                        continuation.resume(returning: Box(avAsset))
                    } else if (info?[PHImageCancelledKey] as? Bool) == true {
                        continuation.resume(throwing: CancellationError())
                    } else if (info?[PHImageResultIsInCloudKey] as? Bool) == true {
                        continuation.resume(throwing: CloudDownloadFailed())
                    } else {
                        continuation.resume(throwing: Failure.unreadable)
                    }
                }
                request.set(id)
            }
        } onCancel: {
            request.cancel()
        }
    }

    /// Photos could not download the video's movie from iCloud (``prepare(assetID:progress:)`` retries it).
    private struct CloudDownloadFailed: Error {}

    static func fileSize(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    }

    /// Carries a non-Sendable AVFoundation object to the task that watches it; each is used by one
    /// task at a time.
    private final class Box<Value>: @unchecked Sendable {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    /// A Photos request's id, for cancelling it from another thread.
    private final class RequestBox: @unchecked Sendable {
        private let lock = NSLock()
        private var id: PHImageRequestID?
        private var cancelled = false

        func set(_ id: PHImageRequestID) {
            lock.lock()
            self.id = id
            let cancel = cancelled
            lock.unlock()
            if cancel { PHImageManager.default().cancelImageRequest(id) }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let id = id
            lock.unlock()
            if let id { PHImageManager.default().cancelImageRequest(id) }
        }
    }
}

extension ConversationVideoInfo {
    /// A movie's length, display size and first-frame poster, by the rule a video sent from the
    /// phone gets (``ConversationVideoImport/describe(_:)``): for a video that arrives as a file,
    /// such as an agent's recording read from the Mac.
    public static func describe(_ asset: AVAsset) async -> ConversationVideoInfo {
        await ConversationVideoImport.describe(asset)
    }
}
#endif

#if canImport(UIKit)
/// A movie file made ready for a conversation as a picked one is (``ConversationVideoImport``): its
/// tracks copied without location, re-encoded at 720p when over the owner's 100 MB, refused when
/// still over it. For a video that arrives from outside the composer (the Share extension's).
public struct ConversationVideoPreparation {
    public init() {}
    public enum Failure: Error, Equatable, Sendable {
        case tooLarge
        case unreadable
    }

    /// `url`'s movie as a pending file. `progress` (0...1) is called on any thread.
    public static func prepare(fileURL url: URL, name: String? = nil,
                               progress: @escaping @Sendable (Double) -> Void) async throws -> ConversationPendingFile {
        do {
            return try await ConversationVideoImport.prepare(fileURL: url, name: name, progress: progress)
        } catch let failure as ConversationVideoImport.Failure {
            throw failure == .tooLarge ? Failure.tooLarge : Failure.unreadable
        }
    }
}
#endif
