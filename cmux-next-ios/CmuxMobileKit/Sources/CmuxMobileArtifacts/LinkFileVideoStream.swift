import CmuxMobileTransport
import CmuxStreamingVideo
import Foundation

/// A video file on the Mac read in parts over the link's `file-preview` service (PROTOCOL.md
/// `file-preview`, "Ranges"): each read is its own channel, `{"path", "offset", "modified",
/// "length"}`, whose header must say it starts at `offset` in the same file (`size`, `modified`
/// and `tag` as the stream's first header said). A Mac that changed the file answers from 0 with
/// another header, which ends the stream (``StreamingVideoError/changed``); a link that dropped
/// is waited for (``StreamingVideoCache`` reads again).
struct LinkFileVideoStreamSource: StreamingVideoSource {
    let link: @Sendable () async -> (any MacLink)?
    let path: String
    let macName: String
    let byteCount: Int64
    let modified: Int64
    let tag: String?
    let contentType: String

    var cacheKey: String { "file-preview:\(macName):\(path):\(byteCount):\(modified):\(tag ?? "")" }

    func read(offset: Int64, length: Int) async throws -> Data {
        let collected = Collected()
        try await read(offset: offset, length: length) { collected.append($0) }
        return collected.data
    }

    /// The Mac sends a range as it reads it: each part goes to `receive` as it lands (at least
    /// 64 KiB at a time, the rest at the end), so a long read plays from its first bytes.
    func read(offset: Int64, length: Int, receive: @Sendable (Data) async throws -> Void) async throws {
        guard let link = await link() else {
            throw StreamingVideoError.unavailable("Connect to \(macName) to keep playing \((path as NSString).lastPathComponent).")
        }
        let channel = try await BodyRouting.open(on: link, service: "file-preview", args: [
            "path": path, "offset": String(offset), "modified": String(modified), "length": String(length),
        ])
        do {
            let header = try await LinkFileArtifactSource.previewHeader(channel, path: path, macName: macName)
            guard Self.continues(header, byteCount: byteCount, modified: modified, tag: tag, offset: offset) else {
                await channel.close(code: "cancelled", reason: "file changed")
                throw StreamingVideoError.changed
            }
            let expected = Int(min(Int64(length), byteCount - offset))
            var sent = 0
            var pending = Data()
            while let chunk = try await LinkFileArtifactSource.receive(channel, within: LinkFileArtifactSource.idleTimeout, macName: macName) {
                try Task.checkCancellation()
                pending.append(chunk)
                guard sent + pending.count <= expected else { throw StreamingVideoError.malformed }
                if pending.count >= 64 * 1024 {
                    sent += pending.count
                    try await receive(pending)
                    pending = Data()
                }
            }
            if let closed = channel.closedBy, !closed.code.isEmpty, closed.code != "eof" {
                throw StreamingVideoError.unavailable(LinkFileArtifactSource.unavailable(closed, path: path, macName: macName).localizedDescription)
            }
            if !pending.isEmpty {
                sent += pending.count
                try await receive(pending)
            }
            guard sent == expected else { throw StreamingVideoError.unavailable("\(macName) stopped sending this video.") }
        } catch {
            await channel.close(code: "cancelled", reason: "stream read ended")
            throw error
        }
    }

    /// Bytes gathered from an ordered read.
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        func append(_ data: Data) { lock.withLock { bytes.append(data) } }
        var data: Data { lock.withLock { bytes } }
    }

    static func continues(_ header: LinkFileArtifactSource.PreviewHeader, byteCount: Int64, modified: Int64,
                          tag: String?, offset: Int64) -> Bool {
        header.size == byteCount && (header.offset ?? 0) == offset && header.modified == modified
            && (tag == nil || header.tag == tag)
    }

    /// The uniform type AVFoundation reads a movie as, by its extension.
    static func contentType(forPath path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "mov", "qt": "com.apple.quicktime-movie"
        case "m4v": "com.apple.m4v-video"
        case "3gp": "public.3gpp"
        default: "public.mpeg-4"
        }
    }
}

extension LinkFileArtifactSource {
    /// A `cmux-stream:` URL that plays the Mac's video at `path` as it arrives, when the Mac's
    /// header says it is large (``StreamingVideoPolicy``) and names its modification time (a Mac
    /// that does not cannot answer from an offset); nil: read it whole, as before. One header
    /// and no bytes each way (`length` 0).
    static func videoStreamURL(path: String, over link: any MacLink, macName: String,
                               reconnect: @escaping @Sendable () async -> (any MacLink)?) async throws -> URL? {
        try await videoStream(path: path, over: link, macName: macName, reconnect: reconnect)?.url
    }

    /// ``videoStreamURL(path:over:macName:reconnect:)`` with the source it reads.
    static func videoStream(path: String, over link: any MacLink, macName: String,
                            reconnect: @escaping @Sendable () async -> (any MacLink)?) async throws -> (url: URL, source: LinkFileVideoStreamSource)? {
        let channel: any LinkChannel
        do {
            channel = try await link.openChannel(service: "file-preview", args: ["path": path, "length": "0"])
        } catch let error as LinkError {
            throw Self.unavailable(error, path: path, macName: macName)
        }
        let header: PreviewHeader
        do {
            header = try await previewHeader(channel, path: path, macName: macName)
        } catch {
            await channel.close(code: "cancelled", reason: "probe failed")
            throw error
        }
        await channel.close(code: "eof", reason: "probed")
        guard StreamingVideoPolicy.streams(byteCount: header.size), let modified = header.modified, modified > 0 else { return nil }
        let source = LinkFileVideoStreamSource(link: reconnect, path: path, macName: macName, byteCount: header.size,
                                               modified: modified, tag: header.tag,
                                               contentType: LinkFileVideoStreamSource.contentType(forPath: path))
        let ext = (path as NSString).pathExtension
        // 1 MiB a read: the link's channel set-up is a round trip, small next to a megabyte.
        return (StreamingVideo.register(source, fileExtension: ext.isEmpty ? "mp4" : ext, chunkBytes: 1 << 20), source)
    }
}

/// A Mac movie opened for a message (``LinkFileArtifactSource/openMovie(path:maximumBytes:)``).
public enum LinkMovie: Sendable {
    /// Read whole to a local copy, kept while the file is held.
    case local(ManagedPreviewFile)
    /// Streamed as it plays (`cmux-stream:`); `head` is its first bytes.
    case stream(url: URL, byteCount: Int64, head: Data)
}
