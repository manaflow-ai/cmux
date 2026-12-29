public import CmuxNextCompat
public import CoreGraphics
public import Observation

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
