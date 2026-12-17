import CmuxSurfaceLatency
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Sends a file to the Mac over the link's `upload` service (PROTOCOL.md):
/// one channel per file, opened with `{name, size, cwd?}`, the bytes as data
/// frames, then the Mac's one reply `{"path","size"}` or `{"error","message"}`.
/// The Mac writes a new file (never replacing one) in
/// `<cwd>/.cmux/attachments/phone-<session>/` when `cwd` is a folder of one
/// of its tabs, else in its own uploads folder, and answers its real path.
public enum LinkUpload {
    /// Bytes per channel write: the link splits larger writes anyway.
    static let chunkBytes = 192 << 10

    public struct Failure: Error, Equatable, Sendable, LocalizedError {
        public var code: String
        public var message: String

        public init(code: String, message: String) {
            self.code = code
            self.message = message
        }

        public var errorDescription: String? { message }
    }

    /// What an upload sends: bytes held in memory (a pasted or camera image),
    /// or a file on the phone, read `chunkBytes` at a time so a file of any
    /// size never sits whole in memory. There is no size cap.
    /// Bytes the link took (or the Mac holds) of the upload's size.
    public typealias OnProgress = @Sendable (_ sent: Int, _ size: Int) -> Void

    public enum Payload: Sendable, Equatable {
        case data(Data)
        case file(URL)
    }

    /// How an upload goes on after its link drops (PROTOCOL.md `upload-resume`): the Mac keeps what
    /// arrived, and the next link sends only the rest. Without one, an upload that loses its link fails.
    public struct Resume: Sendable {
        /// The Mac's link now, waiting for it to come back when it is down; nil once that is given up.
        public var relink: @Sendable () async -> (any MacLink)?
        /// Bytes the Mac holds of the upload's size, after each chunk (and at once when it goes on).
        public var progress: (@Sendable (_ sent: Int, _ size: Int) -> Void)?
        /// Uploads smaller than this go the plain way: one chunk has nothing to go on from.
        public var minimumBytes = 256 << 10
        /// Tries in a row that moved no byte before the upload fails.
        public var idleTries = 6
        /// The wait before a try that follows one that moved no byte (doubling, at most 8 times this).
        public var idleWait: Duration = .milliseconds(500)

        public init(relink: @escaping @Sendable () async -> (any MacLink)?,
                    progress: (@Sendable (_ sent: Int, _ size: Int) -> Void)? = nil) {
            self.relink = relink
            self.progress = progress
        }
    }

    /// Uploads `data` as `name` and returns the file's absolute path on the Mac.
    public static func upload(_ data: Data, name: String, cwd: String?, over link: any MacLink) async throws -> String {
        try await upload(.data(data), name: name, cwd: cwd, over: link)
    }

    /// Streams the file at `url` as `name` and returns its absolute path on the Mac.
    public static func upload(fileAt url: URL, name: String, cwd: String?, over link: any MacLink) async throws -> String {
        try await upload(.file(url), name: name, cwd: cwd, over: link)
    }

    /// Uploads `payload` as `name` and returns the file's absolute path on the Mac.
    /// Nonisolated async: the file reads run off the caller's actor.
    /// `progress` hears the bytes sent of the upload's size after each chunk the link took (and,
    /// resumed, at once with what the Mac already held): the composer's ring is drawn from it.
    public static func upload(_ payload: Payload, name: String, cwd: String?, over link: any MacLink,
                              resume: Resume? = nil,
                              progress: OnProgress? = nil,
                              scope: any SecurityScope = SystemSecurityScope(),
                              latency: SurfaceLatencyReporter = .shared) async throws -> String {
        // One callback for both paths: the caller's, else the resume's own (as before).
        let progress = progress ?? resume?.progress
        switch payload {
        case .data(let data):
            return try await send(name: name, size: data.count, cwd: cwd, over: link, resume: resume, progress: progress,
                                  latency: latency) { offset, count in
                data.subdata(in: data.startIndex + offset..<data.startIndex + offset + count)
            }
        case .file(let url):
            // A Files pick is security-scoped: its access stays open for the whole
            // stream and closes when the upload ends, however it ends.
            let access = ScopedFile(url, scope: scope).open()
            defer { access.close() }
            let handle: FileHandle
            let size: Int
            do {
                handle = try FileHandle(forReadingFrom: url)
                size = Int(try handle.seekToEnd())
                try handle.seek(toOffset: 0)
            } catch {
                throw unreadable(name)
            }
            defer { try? handle.close() }
            // A resumed upload reads from where the Mac says, and the hash reads the file once before.
            var position = 0
            return try await send(name: name, size: size, cwd: cwd, over: link, resume: resume, progress: progress,
                                  latency: latency) { offset, count in
                if offset != position { try handle.seek(toOffset: UInt64(offset)) }
                let chunk = try handle.read(upToCount: count) ?? Data()
                position = offset + chunk.count
                return chunk
            }
        }
    }

    static func unreadable(_ name: String) -> Failure {
        Failure(code: "unreadable", message: String(localized: "mobile.upload.unreadable", defaultValue: "Couldn't read \(name) on this iPhone.", bundle: .module))
    }

    /// ``transfer(name:size:cwd:over:nextChunk:)``, timed for the `upload` latency surface: the whole
    /// transfer, from opening the channel to the Mac's answer, with its bytes when it succeeded.
    /// Every upload (a pasted image, a file, the share extension's) comes through here.
    private static func send(name: String, size: Int, cwd: String?, over link: any MacLink, resume: Resume?,
                             progress: OnProgress?, latency: SurfaceLatencyReporter,
                             nextChunk: (_ offset: Int, _ count: Int) throws -> Data) async throws -> String {
        let token = latency.begin()
        do {
            let path: String
            if let resume, size >= resume.minimumBytes {
                path = try await resumable(name: name, size: size, cwd: cwd, over: link, resume: resume, progress: progress,
                                           nextChunk: nextChunk)
            } else {
                path = try await transfer(name: name, size: size, cwd: cwd, over: link, progress: progress, nextChunk: nextChunk)
            }
            latency.finish(token, surface: .upload, op: "attachment", outcome: .ok, bytes: size)
            return path
        } catch {
            // A cancelled upload is a person's choice, not the link's.
            if let outcome = LatencyOutcome.of(error) { latency.finish(token, surface: .upload, op: "attachment", outcome: outcome) }
            throw error
        }
    }

    /// Opens the channel with `size`, sends `nextChunk(offset, count)` until
    /// `size` bytes went, then reads the Mac's one reply.
    private static func transfer(name: String, size: Int, cwd: String?, over link: any MacLink, progress: OnProgress? = nil,
                                 nextChunk: (_ offset: Int, _ count: Int) throws -> Data) async throws -> String {
        var args = ["name": name, "size": String(size)]
        if let cwd, cwd.hasPrefix("/") { args["cwd"] = cwd }
        let channel: any LinkChannel
        do {
            channel = try await BodyRouting.open(on: link, service: "upload", args: args)
        } catch let error as LinkError {
            throw Failure(code: error.code, message: error.message)
        }
        // Cancelling the upload closes its channel, which ends a wait for the
        // Mac's reply; the stream stops at its next chunk. The caller's file
        // handle and scope then close as the upload returns.
        return try await withTaskCancellationHandler {
            // The Mac may refuse before reading (a folder it won't write to): a
            // failed send is not the answer, the reply is.
            var offset = 0
            progress?(0, size)
            while offset < size {
                if Task.isCancelled {
                    await channel.close(code: "cancelled", reason: "cancelled")
                    throw CancellationError()
                }
                let chunk = (try? nextChunk(offset, min(chunkBytes, size - offset))) ?? Data()
                // The file shrank or stopped reading: cancel rather than hand the Mac a short file.
                guard !chunk.isEmpty else {
                    await channel.close(code: "cancelled", reason: "unreadable")
                    throw unreadable(name)
                }
                // The link's send waits while its outbox is full, so this counts what it took, not
                // what was handed to it at once.
                do { try await channel.send(chunk) } catch { break }
                offset += chunk.count
                progress?(offset, size)
            }
            var reply = Data()
            while let chunk = try await channel.receive() {
                reply.append(chunk)
            }
            try Task.checkCancellation()
            return try path(fromReply: reply)
        } onCancel: {
            Task { await channel.close(code: "cancelled", reason: "cancelled") }
        }
    }

    /// The upload over `upload-resume`: each try opens the channel with the upload's `id` and its
    /// bytes' SHA-256, reads how much the Mac holds, and sends the rest. A try the link cut is
    /// followed by another on the link ``Resume/relink`` gives; a Mac without the service (an
    /// older one) gets the plain upload.
    private static func resumable(name: String, size: Int, cwd: String?, over link: any MacLink, resume: Resume,
                                  progress: OnProgress?, nextChunk: (_ offset: Int, _ count: Int) throws -> Data) async throws -> String {
        var hasher = SHA256()
        var hashed = 0
        while hashed < size {
            try Task.checkCancellation()
            let chunk = (try? nextChunk(hashed, min(1 << 20, size - hashed))) ?? Data()
            guard !chunk.isEmpty else { throw unreadable(name) }
            hasher.update(data: chunk)
            hashed += chunk.count
        }
        var args = ["name": name, "size": String(size), "id": UUID().uuidString.lowercased(),
                    "sha256": hasher.finalize().map { String(format: "%02x", $0) }.joined()]
        if let cwd, cwd.hasPrefix("/") { args["cwd"] = cwd }

        var link = link
        var idle = 0
        var held = -1
        var mismatched = false
        while true {
            try Task.checkCancellation()
            let attempt: Attempt
            do {
                attempt = try await attemptResumable(args: args, name: name, size: size, over: link, progress: progress,
                                                     nextChunk: nextChunk)
            } catch let error as LinkError where error.code == "unknown_service" && held < 0 {
                return try await transfer(name: name, size: size, cwd: cwd, over: link, progress: progress, nextChunk: nextChunk)
            }
            switch attempt {
            case .saved(let path):
                return path
            case .refused(let failure) where failure.code == "hash_mismatch" && !mismatched:
                // The Mac dropped what it held; one more try sends the whole file again.
                mismatched = true
            case .refused(let failure) where failure.code != "busy":
                throw failure
            case .refused, .cut:
                break
            }
            let reached: Int = if case .cut(let offset) = attempt { offset } else { held }
            idle = reached > held ? 0 : idle + 1
            held = max(held, reached)
            guard idle < resume.idleTries else {
                throw Failure(code: "offline", message: String(localized: "mobile.upload.dropped", defaultValue: "The connection dropped before \(name) was sent.", bundle: .module))
            }
            // After a try that moved nothing (a link still coming back, the Mac still closing the
            // last channel) the next one waits a little longer each time.
            if idle > 0 { try await Task.sleep(for: resume.idleWait * (1 << min(idle - 1, 3))) }
            guard let next = await resume.relink() else {
                throw Failure(code: "offline", message: String(localized: "mobile.upload.dropped", defaultValue: "The connection dropped before \(name) was sent.", bundle: .module))
            }
            link = next
        }
    }

    /// How one try of a resumable upload ended.
    private enum Attempt {
        case saved(String)
        /// The Mac's own answer: not a link failure.
        case refused(Failure)
        /// The link cut it with the Mac holding this many bytes (0 when it never said).
        case cut(Int)
    }

    private static func attemptResumable(args: [String: String], name: String, size: Int, over link: any MacLink,
                                         progress: (@Sendable (Int, Int) -> Void)?,
                                         nextChunk: (_ offset: Int, _ count: Int) throws -> Data) async throws -> Attempt {
        let channel: any LinkChannel
        do {
            channel = try await BodyRouting.open(on: link, service: "upload-resume", args: args)
        } catch let error as LinkError where error.code == "unknown_service" {
            throw error
        } catch {
            return .cut(0)
        }
        return try await withTaskCancellationHandler {
            // The Mac's first frame: what it holds, or why it won't take the upload.
            guard let first = try? await channel.receive(),
                  let object = (try? JSONSerialization.jsonObject(with: first)) as? [String: Any] else {
                try Task.checkCancellation()
                if let closed = channel.closedBy, closed.code == "unknown_service" { throw closed }
                await channel.close(code: "cancelled", reason: "no answer")
                return .cut(0)
            }
            guard let start = (object["offset"] as? NSNumber)?.intValue, (0...size).contains(start) else {
                await channel.close(code: "eof", reason: "refused")
                return .refused(Failure(code: object["error"] as? String ?? "failed",
                                        message: object["message"] as? String ?? "The upload failed."))
            }
            var offset = start
            progress?(offset, size)
            while offset < size {
                if Task.isCancelled {
                    await channel.close(code: "cancelled", reason: "cancelled")
                    throw CancellationError()
                }
                let chunk = (try? nextChunk(offset, min(chunkBytes, size - offset))) ?? Data()
                guard !chunk.isEmpty else {
                    await channel.close(code: "cancelled", reason: "unreadable")
                    throw unreadable(name)
                }
                do { try await channel.send(chunk) } catch { break }
                offset += chunk.count
                progress?(offset, size)
            }
            var reply = Data()
            while let chunk = try? await channel.receive() {
                reply.append(chunk)
            }
            try Task.checkCancellation()
            guard let answer = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] else {
                // No answer: the link went. What was handed to the link may not have arrived; the
                // Mac says what it holds when the next try opens.
                return .cut(start)
            }
            if let path = answer["path"] as? String, path.hasPrefix("/") { return .saved(path) }
            return .refused(Failure(code: answer["error"] as? String ?? "failed",
                                    message: answer["message"] as? String ?? "The upload failed."))
        } onCancel: {
            Task { await channel.close(code: "cancelled", reason: "cancelled") }
        }
    }

    /// The path in the Mac's reply, or its refusal.
    public static func path(fromReply reply: Data) throws -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] else {
            throw Failure(code: "closed", message: String(localized: "mobile.upload.closed", defaultValue: "The Mac closed the upload without an answer.", bundle: .module))
        }
        if let path = object["path"] as? String, path.hasPrefix("/") { return path }
        throw Failure(code: object["error"] as? String ?? "failed", message: object["message"] as? String ?? "The upload failed.")
    }

    /// `<cwd>` with a trailing slash removed, or nil.
    public static func folder(_ cwd: String?) -> String? {
        guard var cwd, cwd.hasPrefix("/") else { return nil }
        while cwd.count > 1, cwd.hasSuffix("/") { cwd.removeLast() }
        return cwd
    }
}
