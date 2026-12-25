#if canImport(UIKit)
import AVFoundation
import CmuxMobileShare
import Foundation
import ImageIO
import QuickLookThumbnailing
import UIKit
import UniformTypeIdentifiers

/// Reads what another app shared (`NSExtensionItem` attachments) into a share's folder: each photo,
/// video or file as its own file (a clone on APFS, so a long video costs no time or space), with a
/// small thumbnail. Nothing large is read into memory: files are copied, thumbnails are decoded at
/// their size (ImageIO, AVAssetImageGenerator, Quick Look).
@MainActor
public enum ShareItemImport {
    /// What one attachment is, from the types it offers (a Live Photo is a photo).
    public static func kind(of types: [String]) -> ShareJob.Item.Kind? {
        let utis = types.compactMap(UTType.init)
        if utis.contains(where: { $0.conforms(to: .image) }) { return .image }
        if utis.contains(where: { $0.conforms(to: .movie) || $0.conforms(to: .audiovisualContent) }) { return .video }
        if utis.contains(where: { $0.conforms(to: .fileURL) || $0.conforms(to: .data) || $0.conforms(to: .content) }) {
            // Plain text and a link are the message, not a file.
            if utis.allSatisfy({ $0.conforms(to: .plainText) || $0.conforms(to: .url) }) { return nil }
            return .file
        }
        return nil
    }

    /// Text and links shared with the items (a page's URL from Safari, a note's text): the message.
    public static func text(from providers: [NSItemProvider]) async -> String {
        var parts: [String] = []
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL, !url.isFileURL {
                parts.append(url.absoluteString)
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                      kind(of: provider.registeredTypeIdentifiers) == nil,
                      let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                parts.append(text)
            }
        }
        return parts.joined(separator: "\n")
    }

    /// The providers that are items (photos, videos, files), with a placeholder for each.
    public static func placeholders(for providers: [NSItemProvider]) -> [(NSItemProvider, ShareSheetItem)] {
        providers.prefix(ShareLimits.maxItems).compactMap { provider in placeholder(for: provider).map { (provider, $0) } }
    }

    /// The placeholder for one provider that is an item (nil: text or a link, the message's).
    public static func placeholder(for provider: NSItemProvider) -> ShareSheetItem? {
        guard let kind = kind(of: provider.registeredTypeIdentifiers) else { return nil }
        let name = provider.suggestedName ?? defaultName(kind)
        return ShareSheetItem(kind: kind, name: name, uti: bestType(of: provider, kind: kind)?.identifier ?? "public.data")
    }

    /// Copies `provider`'s item into the share's folder and returns it ready (or failed).
    public static func load(_ provider: NSItemProvider, as placeholder: ShareSheetItem, into inbox: ShareInbox,
                            job: UUID) async -> ShareSheetItem {
        do {
            let (file, type, name) = try await copy(provider, kind: placeholder.kind, into: inbox, job: job)
            return await ready(placeholder, file: file, type: type, name: name, inbox: inbox, job: job)
        } catch {
            return failed(placeholder)
        }
    }

    /// A file picked in the sheet (the attach menu's Files): its kind from its type, so a photo
    /// from Files is a photo tile as a shared one is.
    public static func placeholder(forFile url: URL) -> ShareSheetItem {
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        let kind: ShareJob.Item.Kind = type.conforms(to: .image) ? .image
            : type.conforms(to: .movie) || type.conforms(to: .audiovisualContent) ? .video : .file
        return ShareSheetItem(kind: kind, name: url.lastPathComponent, uti: type.identifier)
    }

    /// Copies a picked file (security scoped, as the Files picker hands it) into the share's folder.
    public static func load(fileAt url: URL, as placeholder: ShareSheetItem, into inbox: ShareInbox,
                            job: UUID) async -> ShareSheetItem {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let file = try inbox.adopt(url, named: url.lastPathComponent, into: job)
            let type = UTType(filenameExtension: url.pathExtension) ?? .data
            return await ready(placeholder, file: file, type: type, name: url.lastPathComponent, inbox: inbox, job: job)
        } catch {
            return failed(placeholder)
        }
    }

    /// The image providers on the clipboard (the attach menu's Paste Image). Reading them is what
    /// asks the person to allow the paste, so this runs on the tap, never while drawing.
    public static func pastedImageProviders(_ pasteboard: UIPasteboard = .general) -> [NSItemProvider] {
        pasteboard.itemProviders.filter { kind(of: $0.registeredTypeIdentifiers) == .image }
    }

    static func ready(_ placeholder: ShareSheetItem, file: String, type: UTType, name: String, inbox: ShareInbox,
                      job: UUID) async -> ShareSheetItem {
        var item = placeholder
        let url = inbox.folder(job).appendingPathComponent(file)
        item.file = file
        item.uti = type.identifier
        item.name = name
        item.byteCount = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        switch item.kind {
        case .image:
            item.thumbnail = imageThumbnail(url)
        case .video:
            let (thumb, duration) = await videoThumbnail(url)
            item.thumbnail = thumb
            item.duration = duration
        case .file:
            item.thumbnail = await fileThumbnail(url)
        }
        item.state = .ready
        return item
    }

    static func failed(_ placeholder: ShareSheetItem) -> ShareSheetItem {
        var item = placeholder
        item.state = .failed(ShareStrings.couldNotRead(item.name))
        return item
    }

    struct Unreadable: Error {}

    static func defaultName(_ kind: ShareJob.Item.Kind) -> String {
        switch kind {
        case .image: "Photo"
        case .video: "Video"
        case .file: "File"
        }
    }

    /// The type to ask the provider for: the original file (HEIC, MOV, PDF) before a converted one.
    static func bestType(of provider: NSItemProvider, kind: ShareJob.Item.Kind) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap(UTType.init)
        let wanted: UTType = switch kind {
        case .image: .image
        case .video: .movie
        case .file: .data
        }
        return types.first { $0.conforms(to: wanted) && !$0.isDynamic } ?? types.first { $0.conforms(to: wanted) }
            ?? types.first { !$0.conforms(to: .fileURL) && !$0.isDynamic }
    }

    /// The item as a file in the share's folder: (file name, its type, the name it is sent as).
    static func copy(_ provider: NSItemProvider, kind: ShareJob.Item.Kind, into inbox: ShareInbox,
                     job: UUID) async throws -> (String, UTType, String) {
        // A Files share hands over a file URL: copied from there (security scoped).
        if kind == .file || provider.registeredTypeIdentifiers.contains(UTType.fileURL.identifier),
           let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? URL, url.isFileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let name = url.lastPathComponent
            let type = UTType(filenameExtension: url.pathExtension) ?? .data
            return (try inbox.adopt(url, named: name, into: job), type, name)
        }
        guard let type = bestType(of: provider, kind: kind) else { throw Unreadable() }
        let base = provider.suggestedName.map { ($0 as NSString).deletingPathExtension } ?? defaultName(kind)
        let ext = type.preferredFilenameExtension ?? "bin"
        // The provider's file lives only inside its callback: cloned into the folder there.
        if let file: String = try? await withCheckedThrowingContinuation({ continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                guard let url else { continuation.resume(throwing: error ?? Unreadable()); return }
                let name = url.pathExtension.isEmpty ? "\(base).\(ext)" : "\(base).\(url.pathExtension)"
                do {
                    continuation.resume(returning: try inbox.adopt(url, named: name, into: job))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }) {
            return (file, type, file)
        }
        // Some apps share a picture as data or a UIImage alone (a screenshot's markup).
        if kind == .image, let image = try? await provider.loadItem(forTypeIdentifier: UTType.image.identifier) as? UIImage,
           let png = image.pngData() {
            let file = try inbox.write(png, named: "\(base).png", into: job)
            return (file, .png, file)
        }
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                if let data { continuation.resume(returning: data) } else { continuation.resume(throwing: error ?? Unreadable()) }
            }
        }
        let file = try inbox.write(data, named: "\(base).\(ext)", into: job)
        return (file, type, file)
    }

    static let thumbnailPixels: CGFloat = 228

    static func imageThumbnail(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    static func videoThumbnail(_ url: URL) async -> (UIImage?, String?) {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: thumbnailPixels, height: thumbnailPixels)
        let image = try? await generator.image(at: .zero).image
        let seconds = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
        return (image.map(UIImage.init(cgImage:)), clock(seconds))
    }

    /// `0:12`, `12:03`, `1:02:03`, as Photos writes a video's length.
    public static func clock(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let total = max(1, Int(seconds.rounded()))
        let (hours, minutes, secs) = (total / 3600, total % 3600 / 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }

    static func fileThumbnail(_ url: URL) async -> UIImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 76, height: 76), scale: 3,
                                                   representationTypes: .thumbnail)
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
    }
}
#endif
