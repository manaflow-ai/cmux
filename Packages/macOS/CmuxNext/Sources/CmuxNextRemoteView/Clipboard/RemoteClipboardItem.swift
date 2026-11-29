public import Foundation

/// One file of a clipboard copy: its name (one path component) and its bytes.
public nonisolated struct RemoteClipboardFile: Sendable, Hashable {
    public var name: String
    public var data: Data

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }
}

/// What a clipboard holds as it travels to and from the host (caps `clipboard.text` and
/// `clipboard.media`).
public nonisolated enum RemoteClipboardItem: Sendable, Hashable {
    case text(String)
    /// A PNG image's bytes.
    case png(Data)
    /// Regular files, in the order copied.
    case files([RemoteClipboardFile])

    /// The core's `CMUX_RD_CLIPBOARD_KIND_*`.
    var kind: UInt32 {
        switch self {
        case .text: 0
        case .png: 1
        case .files: 2
        }
    }

    /// The bytes the core takes: the text's UTF-8, the PNG, or the files container (per file a
    /// big-endian u16 name length, the UTF-8 name, a big-endian u64 data length and the data).
    var payload: Data {
        switch self {
        case let .text(text): Data(text.utf8)
        case let .png(png): png
        case let .files(files): Self.container(files)
        }
    }

    static func container(_ files: [RemoteClipboardFile]) -> Data {
        var out = Data()
        for file in files {
            let name = Data(file.name.utf8)
            withUnsafeBytes(of: UInt16(clamping: name.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(name)
            withUnsafeBytes(of: UInt64(file.data.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(file.data)
        }
        return out
    }

    /// The item of core kind `kind` from its bytes; nil for an unknown kind or a malformed container
    /// (the core checked the bounds and names already).
    static func from(kind: UInt32, bytes: Data) -> RemoteClipboardItem? {
        switch kind {
        case 0: return .text(String(decoding: bytes, as: UTF8.self))
        case 1: return .png(bytes)
        case 2: return files(container: bytes).map(RemoteClipboardItem.files)
        default: return nil
        }
    }

    static func files(container: Data) -> [RemoteClipboardFile]? {
        let bytes = [UInt8](container)
        var files: [RemoteClipboardFile] = []
        var i = 0
        func take(_ n: Int) -> ArraySlice<UInt8>? {
            guard n >= 0, bytes.count - i >= n else { return nil }
            defer { i += n }
            return bytes[i..<(i + n)]
        }
        while i < bytes.count {
            guard let len = take(2) else { return nil }
            let nameLength = len.reduce(0) { Int($0) << 8 | Int($1) }
            guard let name = take(nameLength), let size = take(8) else { return nil }
            let dataLength = size.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard dataLength <= UInt64(Int.max), let data = take(Int(dataLength)) else { return nil }
            files.append(RemoteClipboardFile(name: String(decoding: name, as: UTF8.self), data: Data(data)))
        }
        return files
    }
}

/// Where the host's copied files are written so the Mac's pasteboard can name them: a fresh folder
/// per copy under `root` (`$TMPDIR/cmux-rd-clipboard`), the last `keep` kept and the older ones this
/// stage made removed, so a paste a while later still finds its files and a long session does
/// not fill the disk.
@MainActor
public final class RemoteClipboardFileStage {
    public static let shared = RemoteClipboardFileStage()

    private let root: URL
    private let keep: Int
    private var made: [URL] = []
    private var next = 0

    public init(root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-rd-clipboard", isDirectory: true),
                keep: Int = 4) {
        self.root = root
        self.keep = keep
    }

    /// Writes `files` to a new folder and returns their URLs, in order. A name that is not one
    /// path component is refused (the core refuses those on receipt already).
    public func write(_ files: [RemoteClipboardFile]) throws -> [URL] {
        next += 1
        let folder = root.appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(next)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls: [URL] = []
        for file in files {
            guard Self.isOneComponent(file.name) else { throw CocoaError(.fileWriteInvalidFileName) }
            let url = folder.appendingPathComponent(file.name, isDirectory: false)
            try file.data.write(to: url)
            urls.append(url)
        }
        made.append(folder)
        while made.count > keep {
            // Only a folder this stage made.
            try? FileManager.default.removeItem(at: made.removeFirst())
        }
        return urls
    }

    static func isOneComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255
            && !name.contains("/") && !name.contains("\\") && !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

/// Reads a copy of files from the URLs the pasteboard names: regular files only (folders are not
/// sent), each whole, all within the bound.
public nonisolated enum RemoteClipboardFileReader {
    public enum Read: Equatable, Sendable {
        case none
        case files([RemoteClipboardFile])
        /// Over the bound (bytes together, or more than `maxFiles`); not read.
        case tooLarge(Int)
    }

    public static let maxFiles = 64

    public static func read(_ urls: [URL], maxBytes: Int) -> Read {
        let regular = urls.filter { url in
            url.isFileURL && ((try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false)
        }
        guard !regular.isEmpty else { return .none }
        let total = regular.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        guard regular.count <= maxFiles, total <= maxBytes else { return .tooLarge(total) }
        var files: [RemoteClipboardFile] = []
        var read = 0
        for url in regular {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            read += data.count
            // A file that grew since its size was read.
            guard read <= maxBytes else { return .tooLarge(read) }
            files.append(RemoteClipboardFile(name: url.lastPathComponent, data: data))
        }
        return files.isEmpty ? .none : .files(files)
    }
}
