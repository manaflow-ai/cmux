#if canImport(ImageIO)
public import CoreGraphics
public import Foundation
import ImageIO
public import Observation

/// The one place cmux NEXT encodes a PNG, off the main thread (hang-watch 3cbda935f7).
///
/// `NSBitmapImageRep.representation(using: .png)` on the main actor hung NIGHTLY 2.1 s twice on 2026-11-28
/// (cosmic-gray, build 59518be): a main-actor async job encoding a favicon wrote the PNG's color profile
/// (`ColorSyncProfileCopyData`, a `memmove`) out of pages the system had swapped (20 GB swap), so the main
/// thread waited on page-ins for 2 s while using 1% CPU. The encode's cost is not its pixels: any PNG encode
/// can wait that long under memory pressure, so none runs on the main thread. A caller takes the
/// `CGImage` on the main actor (an `NSImage` stays there) and awaits ``CGImage/pngDataOffMain()``, or reads
/// ``PNGDataURLCache`` from synchronous code. `Tests/CmuxNextAppTests/PNGEncodeCallSiteTests.swift` keeps
/// every other PNG encode out of `Sources`.
nonisolated extension CGImage {
    /// The image as PNG bytes, on the calling thread; `nil` if ImageIO cannot encode it. Call it off the main thread
    /// (``pngDataOffMain()``); a `nonisolated` encoder that already runs detached may call it directly.
    public func pngData() -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        // IMAGEIO_PNG_FILTER_NONE: skip per-row filter search (~3x faster PNG encode, matching PastedImagePNG).
        let options = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGCompressionFilter: 0x08]] as CFDictionary
        CGImageDestinationAddImage(destination, self, options)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// The image as a `data:image/png;base64,` URL, on the calling thread (``pngData()``).
    public func pngDataURL() -> String? {
        pngData().map { "data:image/png;base64," + $0.base64EncodedString() }
    }

    /// ``pngData()`` on a detached utility task: the caller's actor only waits for the answer.
    public func pngDataOffMain() async -> Data? {
        await Task.detached(priority: .utility) { [self] in pngData() }.value
    }

    /// ``pngDataURL()`` on a detached utility task.
    public func pngDataURLOffMain() async -> String? {
        await Task.detached(priority: .utility) { [self] in pngDataURL() }.value
    }

    /// Encodes as PNG and writes to `url` off the caller's actor (hang-watch 3cbda935f7).
    @concurrent
    public func writePNGOffMain(to url: URL, createDirectory: Bool = false) async throws {
        guard let data = pngData() else { throw CocoaError(.fileWriteUnknown) }
        if createDirectory {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try data.write(to: url)
    }
}

/// `data:` URLs of images for synchronous main-actor code (a page's context, a reply built in one pass): a
/// hit answers at once; a miss answers `nil`, encodes on a detached task and then bumps ``revision``, which the
/// caller's observation reads to build again with the icon. Keyed by image identity (a favicon store hands out
/// the same `CGImage` until the icon changes), at most ``limit`` kept. The app owns one (`AppServices.faviconURLs`).
@MainActor @Observable
public final class PNGDataURLCache {
    /// Entries kept before the cache starts over.
    public nonisolated static let limit = 512

    /// Bumped when an encode lands; read it in an observation scope to rebuild with the new URL.
    public private(set) var revision = 0

    private struct Entry {
        let image: CGImage // held so its identity is not reused while kept
        let url: String?
    }

    @ObservationIgnored private var entries: [ObjectIdentifier: Entry] = [:]
    @ObservationIgnored private var pending: [ObjectIdentifier: Task<Void, Never>] = [:]
    @ObservationIgnored private let encode: @Sendable (CGImage) -> String?

    /// `encode` runs on a detached task (tests pass one that records `Thread.isMainThread`).
    public init(encode: @escaping @Sendable (CGImage) -> String? = { $0.pngDataURL() }) {
        self.encode = encode
    }

    /// `image`'s URL when encoded, else `nil` with its encode started (once per image).
    public func dataURL(_ image: CGImage) -> String? {
        let key = ObjectIdentifier(image)
        if let entry = entries[key], entry.image === image { return entry.url }
        guard pending[key] == nil else { return nil }
        // task-owner: pending[key]; one detached encode, ends on its own and removes itself.
        pending[key] = Task { [weak self, encode] in
            let url = await Task.detached(priority: .utility) { encode(image) }.value
            guard let self else { return }
            self.pending[key] = nil
            if self.entries.count >= Self.limit { self.entries = [:] }
            self.entries[key] = Entry(image: image, url: url)
            self.revision &+= 1
        }
        return nil
    }

    /// The URLs of `images`, encoding the misses off the main thread and waiting for them: for async callers.
    public func dataURLs(_ images: [CGImage]) async -> [String?] {
        var urls: [String?] = []
        urls.reserveCapacity(images.count)
        for image in images {
            if let url = dataURL(image) { urls.append(url); continue }
            await pending[ObjectIdentifier(image)]?.value
            let entry = entries[ObjectIdentifier(image)]
            urls.append(entry?.image === image ? entry?.url : nil)
        }
        return urls
    }
}
#endif
