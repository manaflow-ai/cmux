import AVFoundation
import Foundation

/// Answers AVFoundation's reads of a streamed video (``StreamingVideo``) from its cache.
///
/// The player asks first for the file's size and type (the content information request), then
/// for byte ranges: the movie's index, the frames it plays next, and after a seek the frames at
/// the new time (it cancels the reads it no longer needs). Each range is answered chunk by chunk
/// as the chunks arrive, so the player's loaded time ranges, the lighter bar of its scrubber, grow
/// with the bytes that came, and playback starts on the first ones.
final class StreamingVideoLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let cache: StreamingVideoCache
    let queue = DispatchQueue(label: "cmux.streaming-video.loader")
    /// The reads in progress, by request: cancelled when the player cancels the request.
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private let lock = NSLock()

    init(cache: StreamingVideoCache) {
        self.cache = cache
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        let source = cache.source
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = source.contentType
            info.contentLength = source.byteCount
            info.isByteRangeAccessSupported = true
        }
        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        let start = dataRequest.currentOffset
        let end: Int64 = dataRequest.requestsAllDataToEndOfResource
            ? source.byteCount
            : min(source.byteCount, dataRequest.requestedOffset + Int64(dataRequest.requestedLength))
        StreamingVideo.log.info("video.range start=\(start, privacy: .public) end=\(end, privacy: .public) to_end=\(dataRequest.requestsAllDataToEndOfResource, privacy: .public)")
        let request = LoadingRequest(loadingRequest)
        let key = ObjectIdentifier(loadingRequest)
        #if DEBUG
        let traced = cache
        let event = "q\(start / 1024)k-\(dataRequest.requestsAllDataToEndOfResource ? "end" : "\(end / 1024)k")"
        Task { await traced.note(event) }
        #endif
        // Held while the task is made, so its end (``forget``) never runs before it is recorded.
        lock.lock()
        defer { lock.unlock() }
        let task = Task { [cache, queue, weak self] in
            var offset = start
            do {
                while offset < end {
                    try Task.checkCancellation()
                    // To the next chunk boundary: each piece is answered as soon as its chunk lands.
                    let piece = Int64(StreamingVideoPolicy.answerBytes)
                    let boundary = (offset / piece + 1) * piece
                    let length = Int(min(end, boundary) - offset)
                    let bytes = try await cache.data(offset: offset, length: length)
                    guard !bytes.isEmpty else { throw StreamingVideoError.malformed }
                    try Task.checkCancellation()
                    queue.sync { request.value.dataRequest?.respond(with: bytes) }
                    offset += Int64(bytes.count)
                }
                queue.sync { request.value.finishLoading() }
            } catch is CancellationError {
                // The player cancelled the request (a seek, the player closed): nothing to answer.
            } catch {
                queue.sync {
                    if !request.value.isCancelled { request.value.finishLoading(with: error) }
                }
                // The item may only stall on a failed read; a viewer that says so listens for this.
                NotificationCenter.default.post(name: StreamingVideo.didFail, object: cache)
            }
            self?.forget(key)
        }
        tasks[key] = task
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(loadingRequest)
        lock.withLock { tasks.removeValue(forKey: key) }?.cancel()
        #if DEBUG
        let traced = cache
        let event = "x\((loadingRequest.dataRequest?.currentOffset ?? -1) / 1024)k"
        Task { await traced.note(event) }
        #endif
    }

    private func forget(_ key: ObjectIdentifier) {
        lock.withLock { _ = tasks.removeValue(forKey: key) }
    }

    /// Cancels every read (the stream is released).
    func cancelAll() {
        let running = lock.withLock { () -> [Task<Void, Never>] in
            defer { tasks = [:] }
            return Array(tasks.values)
        }
        for task in running { task.cancel() }
    }
}

/// AVFoundation's request, carried into the read's task: it is only touched on the loader's queue.
private struct LoadingRequest: @unchecked Sendable {
    let value: AVAssetResourceLoadingRequest
    init(_ value: AVAssetResourceLoadingRequest) { self.value = value }
}
