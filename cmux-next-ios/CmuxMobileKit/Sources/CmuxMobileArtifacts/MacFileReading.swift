import CmuxMobileTransport
import Foundation

/// Reads parts of a Mac's files for a page this iPhone shows from that Mac (`MacFileSchemeHandler`):
/// one read is one `file-preview` channel (PROTOCOL.md `file-preview`, "Ranges").
public protocol MacFileReading: Sendable {
    /// Opens a read of `path` (absolute, on the Mac `macID`; nil: the focused Mac) from `offset`
    /// (`modified`: the header an earlier read gave; a Mac honours the offset only for that file),
    /// `length` bytes or to the end (nil). Throws ``MacFileRefusal``.
    func open(path: String, macID: String?, offset: Int64, length: Int64?, modified: Int64?) async throws -> any MacFileBody
}

/// One read: its header, then its bytes.
public protocol MacFileBody: AnyObject, Sendable {
    /// The whole file's size.
    var size: Int64 { get }
    /// The first byte the read sends: an older Mac always sends the whole file from 0.
    var offset: Int64 { get }
    /// The file's modification time (ms) as the Mac read it (nil: an older Mac).
    var modified: Int64? { get }
    /// What changes whenever the file's bytes may have (nil: an older Mac).
    var tag: String? { get }
    /// The next bytes, or nil at the end of the read. Throws ``MacFileRefusal``.
    func next() async throws -> Data?
    func cancel() async
}

/// Why a read did not happen or did not finish.
public struct MacFileRefusal: Error, LocalizedError, Equatable, Sendable {
    public var code: String
    public var message: String
    public var errorDescription: String? { message }

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    /// No link to the Mac came up in time.
    public static let noLink = "no_link"
    /// The Mac stopped sending (a link drop, a Mac asleep): the read may go on from where it stopped.
    public static let stalled = "stalled"

    /// The read may be tried again from where it stopped (the link, not the Mac, ended it).
    public var isTransient: Bool {
        [Self.noLink, Self.stalled, "io", "closed", "cancelled", "no-link", "dropped", "timeout", "overflow", "busy"].contains(code)
    }

    /// The HTTP status a page sees for it.
    public var httpStatus: Int {
        switch code {
        case "not_found", "not_a_folder": 404
        case "forbidden", "privacy", "unreadable", "unpaired": 403
        case "bad_request": 400
        case "unknown_service": 501
        case Self.noLink, Self.stalled: 504
        default: 502
        }
    }
}

/// ``MacFileReading`` over the Mac's link: `link(macID)` is that Mac's link, waiting for it to
/// come up for a while when it is down (a tab restored at launch, a redial).
public struct LinkMacFileReader: MacFileReading {
    let link: @Sendable (_ macID: String?) async -> (any MacLink)?
    let macName: @Sendable (_ macID: String?) async -> String
    /// How long a read waits for its next bytes before it counts as stalled.
    let idle: Duration

    public init(idle: Duration = LinkFileArtifactSource.idleTimeout,
                macName: @escaping @Sendable (_ macID: String?) async -> String,
                link: @escaping @Sendable (_ macID: String?) async -> (any MacLink)?) {
        self.link = link
        self.macName = macName
        self.idle = idle
    }

    public func open(path: String, macID: String?, offset: Int64, length: Int64?, modified: Int64?) async throws -> any MacFileBody {
        let name = await macName(macID)
        guard let link = await link(macID) else {
            throw MacFileRefusal(code: MacFileRefusal.noLink, message: "Connect to \(name) to open \((path as NSString).lastPathComponent).")
        }
        var args = ["path": path]
        if offset > 0, let modified {
            args["offset"] = String(offset)
            args["modified"] = String(modified)
        }
        if let length { args["length"] = String(length) }
        let channel: any LinkChannel
        do {
            channel = try await BodyRouting.open(on: link, service: "file-preview", args: args)
        } catch let error as LinkError {
            throw Self.refusal(error, path: path, macName: name)
        }
        do {
            guard let first = try await LinkFileArtifactSource.receive(channel, within: idle, macName: name) else {
                if let closed = channel.closedBy { throw Self.refusal(closed, path: path, macName: name) }
                throw MacFileRefusal(code: MacFileRefusal.stalled, message: "\(name) closed the read of \((path as NSString).lastPathComponent).")
            }
            guard first.count <= 1024, let header = try? JSONDecoder().decode(Header.self, from: first), header.size >= 0 else {
                throw MacFileRefusal(code: "bad_header", message: "Couldn't read the file size from \(name).")
            }
            return LinkMacFileBody(channel: channel, header: header, path: path, macName: name, idle: idle)
        } catch let error as ArtifactUnavailable {
            await channel.close(code: "cancelled", reason: "read ended")
            throw MacFileRefusal(code: MacFileRefusal.stalled, message: error.message)
        } catch let error as LinkError {
            await channel.close(code: "cancelled", reason: "read ended")
            throw Self.refusal(error, path: path, macName: name)
        } catch {
            await channel.close(code: "cancelled", reason: "read ended")
            throw error
        }
    }

    struct Header: Decodable {
        var size: Int64
        var offset: Int64?
        var modified: Int64?
        var tag: String?
    }

    static func refusal(_ error: LinkError, path: String, macName: String) -> MacFileRefusal {
        MacFileRefusal(code: error.code, message: LinkFileArtifactSource.unavailable(error, path: path, macName: macName).message)
    }
}

final class LinkMacFileBody: MacFileBody, @unchecked Sendable {
    let channel: any LinkChannel
    let size: Int64
    let offset: Int64
    let modified: Int64?
    let tag: String?
    let path: String
    let macName: String
    let idle: Duration

    init(channel: any LinkChannel, header: LinkMacFileReader.Header, path: String, macName: String, idle: Duration) {
        self.channel = channel
        size = header.size
        offset = header.offset ?? 0
        modified = header.modified
        tag = header.tag
        self.path = path
        self.macName = macName
        self.idle = idle
    }

    func next() async throws -> Data? {
        do {
            if let chunk = try await LinkFileArtifactSource.receive(channel, within: idle, macName: macName) { return chunk }
        } catch let error as ArtifactUnavailable {
            throw MacFileRefusal(code: MacFileRefusal.stalled, message: error.message)
        } catch let error as LinkError {
            throw LinkMacFileReader.refusal(error, path: path, macName: macName)
        }
        if let closed = channel.closedBy, !closed.code.isEmpty, closed.code != "eof" {
            throw LinkMacFileReader.refusal(closed, path: path, macName: macName)
        }
        return nil
    }

    func cancel() async {
        await channel.close(code: "cancelled", reason: "page stopped")
    }
}

/// ``MacFileReading`` from a folder on this device, as the Mac's `file-preview` answers (tests,
/// demos): `root` stands for the Mac's `/`; refusals use the Mac's codes.
public struct DirectoryMacFileReader: MacFileReading {
    let root: URL
    let chunk: Int
    public init(root: URL, chunk: Int = 64 * 1024) {
        self.root = root
        self.chunk = chunk
    }

    public func open(path: String, macID: String?, offset: Int64, length: Int64?, modified: Int64?) async throws -> any MacFileBody {
        // The file a link names: a symlink's own attributes are the link's (its 14 bytes), not the file's.
        let url = root.appendingPathComponent(String(path.drop { $0 == "/" })).resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw MacFileRefusal(code: "not_found", message: "\((path as NSString).lastPathComponent) isn't on the Mac anymore.")
        }
        guard !isDirectory.boolValue else { throw MacFileRefusal(code: "bad_request", message: "not a regular file") }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let stamp = Int64(((attributes[.modificationDate] as? Date) ?? .distantPast).timeIntervalSince1970 * 1000)
        let start = (modified == stamp && offset <= size) ? offset : 0
        let count = min(length ?? (size - start), size - start)
        let handle = try FileHandle(forReadingFrom: url)
        try handle.seek(toOffset: UInt64(start))
        return DirectoryMacFileBody(handle: handle, size: size, offset: start, remaining: count, modified: stamp, chunk: chunk)
    }
}

final class DirectoryMacFileBody: MacFileBody, @unchecked Sendable {
    let handle: FileHandle
    let size: Int64
    let offset: Int64
    let modified: Int64?
    var tag: String? { modified.map { "\(size)-\($0)" } }
    let chunk: Int
    private let lock = NSLock()
    private var remaining: Int64

    init(handle: FileHandle, size: Int64, offset: Int64, remaining: Int64, modified: Int64, chunk: Int) {
        self.handle = handle
        self.size = size
        self.offset = offset
        self.remaining = remaining
        self.modified = modified
        self.chunk = chunk
    }

    func next() async throws -> Data? {
        try lock.withLock {
            guard remaining > 0 else { return nil }
            let data = try handle.read(upToCount: Int(min(Int64(chunk), remaining))) ?? Data()
            guard !data.isEmpty else { return nil }
            remaining -= Int64(data.count)
            return data
        }
    }

    func cancel() async { try? handle.close() }
}

/// ``MacFileReading`` from a closure that gives a file's bytes or throws (demos, tests): a thrown
/// ``MacFileRefusal`` is the Mac's refusal, anything else an `io` one.
public struct ClosureMacFileReader: MacFileReading {
    let read: @Sendable (_ path: String) async throws -> Data

    public init(read: @escaping @Sendable (_ path: String) async throws -> Data) {
        self.read = read
    }

    public func open(path: String, macID: String?, offset: Int64, length: Int64?, modified: Int64?) async throws -> any MacFileBody {
        let data: Data
        do {
            data = try await read(path)
        } catch let refusal as MacFileRefusal {
            throw refusal
        } catch {
            throw MacFileRefusal(code: "io", message: (error as? LocalizedError)?.errorDescription ?? "Couldn't read \((path as NSString).lastPathComponent).")
        }
        let size = Int64(data.count)
        let start = modified == 1 && offset <= size ? offset : 0
        let count = min(length ?? (size - start), size - start)
        return DataMacFileBody(data: data.subdata(in: Int(start)..<Int(start + count)), size: size, offset: start)
    }
}

final class DataMacFileBody: MacFileBody, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    let size: Int64
    let offset: Int64
    var modified: Int64? { 1 }
    var tag: String? { "\(size)-1" }

    init(data: Data, size: Int64, offset: Int64) {
        self.data = data
        self.size = size
        self.offset = offset
    }

    func next() async throws -> Data? {
        lock.withLock {
            defer { data = nil }
            return data?.isEmpty == false ? data : nil
        }
    }

    func cancel() async {}
}
