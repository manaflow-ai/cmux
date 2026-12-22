#if canImport(UIKit)
import CmuxConversationCore
import CmuxStreamingVideo
import Foundation

/// A conversation video's bytes read in parts from its backend (``ConversationVideoRangeBackend``).
struct ConversationVideoStreamSource: StreamingVideoSource {
    let reader: ConversationVideoRangeReader
    let byteCount: Int64
    let contentType: String
    let cacheKey: String

    func read(offset: Int64, length: Int) async throws -> Data {
        let range = try await reader(offset, length)
        // The owner names each read's file size: another one is another file.
        if range.byteCount >= 0, range.byteCount != byteCount { throw StreamingVideoError.changed }
        return range.data
    }

    /// The uniform type AVFoundation reads a movie as, from its file name.
    static func contentType(name: String?, uti: String?) -> String {
        if let uti, uti.contains("."), !uti.contains("/") { return uti }
        switch (name.map { ($0 as NSString).pathExtension.lowercased() } ?? "") {
        case "mov", "qt": return "com.apple.quicktime-movie"
        case "m4v": return "com.apple.m4v-video"
        default: return "public.mpeg-4"
        }
    }
}

extension ConversationStore {
    /// A `cmux-stream:` URL that plays a large received video as it arrives (``StreamingVideoPolicy``),
    /// or nil to play it as before: whole, from ``videoData(for:)``. A video of unknown size asks
    /// its backend for one byte to learn it.
    func videoStreamURL(for attachment: ConversationAttachment) async -> URL? {
        guard let reader = videoRangeReader(for: attachment) else { return nil }
        var size = attachment.file?.byteCount ?? 0
        if size <= 0 { size = (try? await reader(0, 1))?.byteCount ?? 0 }
        guard StreamingVideoPolicy.streams(byteCount: size) else { return nil }
        let name = attachment.file?.name
        let source = ConversationVideoStreamSource(
            reader: reader, byteCount: size,
            contentType: ConversationVideoStreamSource.contentType(name: name, uti: attachment.file?.uti),
            cacheKey: "conversation:\(attachment.id)"
        )
        let ext = name.map { ($0 as NSString).pathExtension } ?? ""
        return StreamingVideo.register(source, fileExtension: ext.isEmpty ? "mp4" : ext)
    }
}
#endif
