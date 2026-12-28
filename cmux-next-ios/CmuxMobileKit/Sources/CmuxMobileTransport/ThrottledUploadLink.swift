import Foundation

// Test and DEBUG-demo only: never compiled into a Production build.
#if DEBUG

/// An in-process Mac for the `upload` service whose channel takes `bytesPerSecond`: the app's own
/// ``LinkUpload`` streams into it, so a demo or a capture sees the composer's progress move as it
/// does on a slow network, from the bytes the link took (no Mac, no timer standing in for one).
///
/// A file whose name contains one of `failing` is refused by the "Mac" after 40% of it arrived,
/// as a link that drops past the resume's patience is: every try until `failFor` after its first
/// refusal, longer than the composer's 10 s quiet bound plus its longest backoff, so its own retries
/// fail too and the chip shows the failure; a try after that goes.
public final class ThrottledUploadLink: MacLink, @unchecked Sendable {
    public let transport: TransportKind = .webRTC
    public let states: AsyncStream<LinkState>
    private let bytesPerSecond: Int
    private let failing: Set<String>
    private let lock = NSLock()
    private let failFor: Duration
    private var firstRefusal: [String: ContinuousClock.Instant] = [:]
    private let hold: DemoUploadHold?

    /// - Parameter hold: each upload stops halfway until `hold` is released (``DemoUploadHold``).
    public init(bytesPerSecond: Int, failing: Set<String> = [], failFor: Duration = .seconds(25), hold: DemoUploadHold? = nil) {
        self.bytesPerSecond = max(1, bytesPerSecond)
        self.failing = failing
        self.failFor = failFor
        self.hold = hold
        states = AsyncStream { continuation in
            continuation.yield(.connected(.webRTC, .direct, rttMillis: 40))
        }
    }

    /// An ``AttachmentUploads/Uploader`` over a link of its own at `bytesPerSecond`, held halfway
    /// when the environment asks (``DemoUploadHold/fromEnvironment(_:)``).
    @MainActor public static func uploader(bytesPerSecond: Int, failing: Set<String> = []) -> AttachmentUploads.Uploader {
        let link = ThrottledUploadLink(bytesPerSecond: bytesPerSecond, failing: failing, hold: DemoUploadHold.fromEnvironment())
        return { payload, name, progress in
            try await LinkUpload.upload(payload, name: name, cwd: nil, over: link, progress: progress)
        }
    }

    public func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        guard service == "upload" else { throw LinkError(code: "unknown_service", message: service) }
        let name = args["name"] ?? "file"
        let size = Int(args["size"] ?? "") ?? 0
        let fails = failing.contains { name.contains($0) } && lock.withLock { () -> Bool in
            guard let first = firstRefusal[name] else { return true }
            return first.duration(to: .now) < failFor
        }
        return Channel(name: name, size: size, bytesPerSecond: bytesPerSecond, failAt: fails ? size * 2 / 5 : nil,
                       hold: hold, holdAt: size / 2) { [weak self] in
            guard let self else { return }
            self.lock.withLock { if self.firstRefusal[name] == nil { self.firstRefusal[name] = .now } }
        }
    }

    public func ping() async throws -> UInt32 { 40 }
    public func close() async {}

    final class Channel: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        private let name: String
        private let size: Int
        private let bytesPerSecond: Int
        private let failAt: Int?
        private let hold: DemoUploadHold?
        private let holdAt: Int
        private let refused: @Sendable () -> Void
        private let lock = NSLock()
        private var received = 0
        private var closed = false
        private var answered = false

        init(name: String, size: Int, bytesPerSecond: Int, failAt: Int?, hold: DemoUploadHold? = nil, holdAt: Int = 0,
             refused: @escaping @Sendable () -> Void = {}) {
            self.name = name
            self.size = size
            self.bytesPerSecond = bytesPerSecond
            self.failAt = failAt
            self.hold = hold
            self.holdAt = holdAt
            self.refused = refused
        }

        /// Takes the chunk at the link's rate, as a link whose outbox is full makes its sender wait.
        func send(_ data: Data) async throws {
            if lock.withLock({ closed }) { throw LinkError(code: "closed", message: "closed") }
            if let failAt, lock.withLock({ received }) >= failAt {
                refused()
                throw LinkError(code: "closed", message: "The connection dropped.")
            }
            if let hold, lock.withLock({ received }) >= holdAt { try await hold.wait() }
            try await Task.sleep(for: .seconds(Double(data.count) / Double(bytesPerSecond)))
            lock.withLock { received += data.count }
        }

        func receive() async throws -> Data? {
            // A file of one chunk never reaches the halfway point: its answer waits instead (a
            // refusal answers at once).
            if let hold, failAt == nil { try await hold.wait() }
            let (done, got) = lock.withLock { () -> (Bool, Int) in
                defer { answered = true }
                return (answered || closed, received)
            }
            if done { return nil }
            if let failAt, got >= failAt {
                refused()
                return Data(#"{"error":"offline","message":"The connection to the Mac dropped."}"#.utf8)
            }
            let path = "/Users/demo/project/.cmux/attachments/phone-demo/\(name)"
            let reply = try JSONSerialization.data(withJSONObject: ["path": path, "size": got])
            return reply
        }

        func close(code: String, reason: String) async {
            lock.withLock { closed = true }
        }
    }
}
#endif

#if DEBUG
/// `CMUX_MOBILE_DEMO_UPLOAD_HOLD=1`: the demo link's uploads stop halfway until a UI test posts the
/// Darwin notification ``releaseName`` (`notify_post`, which reaches the app from the test runner),
/// so a test reads the composer while its uploads are surely still running, however long the
/// launch took, then lets them land. Released once, it stays released.
public final class DemoUploadHold: @unchecked Sendable {
    public static let releaseName = "dev.cmux.mobile.demo.upload.release"
    public static let shared = DemoUploadHold(observing: true)

    private let lock = NSLock()
    private var released = false

    /// `observing`: release on ``releaseName`` (the shared hold); a test's own hold is released by hand.
    public init(observing: Bool = false) {
        guard observing else { return }
        #if canImport(Darwin)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            DemoUploadHold.shared.release()
        }, Self.releaseName as CFString, nil, .deliverImmediately)
        #endif
    }

    /// The shared hold when the environment asks for one.
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> DemoUploadHold? {
        environment["CMUX_MOBILE_DEMO_UPLOAD_HOLD"] == "1" ? shared : nil
    }

    public var isReleased: Bool { lock.withLock { released } }

    public func release() { lock.withLock { released = true } }

    /// Returns once released; throws when the upload is cancelled meanwhile (a tap on its ring).
    public func wait() async throws {
        while !isReleased { try await Task.sleep(for: .milliseconds(50)) }
    }
}
#endif

#if DEBUG
/// The demo's composer attachments (`CMUX_MOBILE_DEMO_ATTACH`), for captures of the upload chips:
/// what to attach, how big, how fast the demo Mac takes it and which names it refuses.
public struct DemoUploadPlan: Sendable {
    public enum Kind: String, Sendable { case image, video, file }
    public var kinds: [Kind]
    /// A video's or a file's size.
    public var bytes: Int
    /// `CMUX_MOBILE_DEMO_UPLOAD_BPS`: the demo link's rate (default 512 KB/s; "slow" 64 KB/s).
    public var bytesPerSecond: Int
    /// `CMUX_MOBILE_DEMO_UPLOAD_FAIL`: names (or parts of names) the demo Mac refuses at 40%.
    public var failing: Set<String>

    /// The plan the environment asks for, or nil when it asks for none.
    /// `CMUX_MOBILE_DEMO_ATTACH`: a comma list of `image`, `video`, `file`, or `many` (two of each).
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> DemoUploadPlan? {
        guard let spec = environment["CMUX_MOBILE_DEMO_ATTACH"], !spec.isEmpty else { return nil }
        var kinds: [Kind] = []
        for word in spec.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if word == "many" { kinds += [.image, .video, .file, .image, .video, .file] } else if let kind = Kind(rawValue: word) { kinds.append(kind) }
        }
        let rate = environment["CMUX_MOBILE_DEMO_UPLOAD_BPS"]
        let bytesPerSecond = rate == "slow" ? 64 << 10 : Int(rate ?? "") ?? 512 << 10
        let failing = Set((environment["CMUX_MOBILE_DEMO_UPLOAD_FAIL"] ?? "").split(separator: ",").map(String.init))
        return DemoUploadPlan(kinds: kinds, bytes: Int(environment["CMUX_MOBILE_DEMO_ATTACH_BYTES"] ?? "") ?? 3 << 20,
                              bytesPerSecond: bytesPerSecond, failing: failing)
    }

    /// The demo's uploader when the environment sets a rate (with or without attachments).
    @MainActor public static func uploaderFromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> AttachmentUploads.Uploader? {
        guard environment["CMUX_MOBILE_DEMO_ATTACH"] != nil || environment["CMUX_MOBILE_DEMO_UPLOAD_BPS"] != nil,
              let plan = fromEnvironment(environment.merging(["CMUX_MOBILE_DEMO_ATTACH": "file"]) { own, _ in own }) else { return nil }
        return ThrottledUploadLink.uploader(bytesPerSecond: plan.bytesPerSecond, failing: plan.failing)
    }

    /// The `index`th attachment's name: numbered per kind, so a failing name picks one.
    public func name(_ index: Int) -> String {
        let kind = kinds[index]
        let number = kinds[...index].filter { $0 == kind }.count
        switch kind {
        case .image: return "Photo \(number).png"
        case .video: return "Clip \(number).mov"
        case .file: return "build-\(number).log"
        }
    }

    /// A file of `bytes` in the temporary folder, made once per name.
    public func file(_ name: String) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("demo-uploads", isDirectory: true)
            .appendingPathComponent(name)
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size == bytes { return url }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = Data("demo upload line for the composer's progress ring\n".utf8)
        var data = Data(capacity: bytes)
        while data.count < bytes { data.append(line) }
        data.count = bytes
        return (try? data.write(to: url)) == nil ? nil : url
    }
}
#endif
