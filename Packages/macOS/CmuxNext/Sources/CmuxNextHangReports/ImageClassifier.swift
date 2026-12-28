import Foundation
import MachO

/// Decides what a report may say about the image of a frame (hang-reports-DESIGN.md section 3).
///
/// An image is named only when it is ours (loaded from inside the running app bundle, or a name
/// in ``ownNamePrefixes``) or Apple's (loaded from `/System/` or `/usr/lib/` on the sealed system
/// volume or an OS cryptex, or, for a name with no loaded image, a framework or library of that
/// exact name in those folders). `/System/Volumes/` (the firmlinked Data volume holds every user's
/// files there), the firmlinked writable folders under `/System/Library/`, and any path with `.`,
/// `..` or empty components are never Apple's. The name sent is
/// the last path component, and only when it matches ``namePattern`` and holds none of
/// ``forbiddenTerms``. Every other image is ``HangReportFrame/other``: no name, UUID or offset.
///
/// ```swift
/// let classifier = ImageClassifier(appBundlePath: Bundle.main.bundlePath,
///                                  forbiddenTerms: ImageClassifier.personalTerms())
/// let frame = classifier.frame(image: loaded, offset: 0x1234)
/// ```
public nonisolated struct ImageClassifier: Sendable {
    /// Who an image belongs to.
    public enum Owner: Sendable, Equatable {
        case ours
        case apple
        case other
    }

    /// Image names that are ours wherever they load from (prefix match, case-sensitive).
    public static let ownNamePrefixes = ["cmux", "Cmux", "GhosttyKit", "Chromium Embedded Framework", "Sparkle", "Sentry"]
    /// The characters and length a sent image name may have.
    public static let namePattern = #"^[A-Za-z0-9 ._+()\-]{1,64}$"#
    /// The largest offset a frame may name (the server's limit, 2^40).
    public static let maxOffset: UInt64 = 1 << 40
    /// The folders whose images are Apple's (minus ``notApplePathPrefixes``).
    public static let applePathPrefixes = ["/System/", "/usr/lib/"]
    /// Folders under ``applePathPrefixes`` that are not the sealed system volume: `/System/Volumes/`
    /// holds the Data volume (`/System/Volumes/Data/Users/<name>/...`) and other writable volumes,
    /// and the firmlinked folders below live on the Data volume.
    public static let notApplePathPrefixes = [
        "/System/Volumes/", "/System/Library/Caches/", "/System/Library/Assets/", "/System/Library/AssetsV2/",
        "/System/Library/PreinstalledAssets/", "/System/Library/PreinstalledAssetsV2/", "/System/Library/Speech/",
        "/System/Library/CoreServices/CoreTypes.bundle/Contents/Library/",
    ]
    /// The OS cryptexes under `/System/Volumes/`: Apple's sealed images (macOS 13 and later).
    public static let cryptexSystemPrefixes = [
        "/System/Volumes/Preboot/Cryptexes/OS/System/", "/System/Volumes/Preboot/Cryptexes/App/System/",
    ]

    private let appBundlePath: String?
    private let rawForbiddenTerms: @Sendable () -> [String]
    private let systemImageExists: @Sendable (String) -> Bool
    private let validator = HangReportByteValidator()

    /// - Parameters:
    ///   - appBundlePath: The running app's bundle (`Bundle.main.bundlePath`); images inside it are ours.
    ///   - forbiddenTerms: Words a sent name must not hold (the user's short and full name, the
    ///     host name; ``personalTerms()``), compared case-insensitively; terms under 4 letters, and
    ///     words of our own vocabulary (``isOwnWord(_:)``), are ignored. Read at each name
    ///     check, never at init: ``personalTerms()`` does an OpenDirectory lookup, so the app
    ///     passes a value computed once on the first check (a utility task or the service actor).
    ///   - systemImageExists: Whether an image of that name exists in an Apple folder (the default
    ///     looks on disk); tests pass a fixed answer.
    public init(appBundlePath: String?, forbiddenTerms: @autoclosure @escaping @Sendable () -> [String],
                systemImageExists: @escaping @Sendable (String) -> Bool = { ImageClassifier.systemImageOnDisk($0) }) {
        self.appBundlePath = appBundlePath.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        self.rawForbiddenTerms = forbiddenTerms
        self.systemImageExists = systemImageExists
    }

    /// The frame for an address in `image` (from ``ImageResolving``), or ``HangReportFrame/other``.
    public func frame(image: LoadedImage?, address: UInt64) -> HangReportFrame {
        var cached: PreparedForbiddenTerms?
        return frame(image: image, address: address, preparedTerms: &cached)
    }

    /// The frame at `offset` into a loaded image, or ``HangReportFrame/other``.
    public func frame(image: LoadedImage, offset: UInt64) -> HangReportFrame {
        var cached: PreparedForbiddenTerms?
        return frame(image: image, offset: offset, preparedTerms: &cached)
    }

    /// The frame of a MetricKit call stack frame: `loaded` is the image with its UUID in this
    /// process (nil when none matches, for example after an update), `name` MetricKit's
    /// `binaryName`.
    public func frame(metricKitName name: String?, uuid: String?, offset: UInt64?, loaded: LoadedImage?) -> HangReportFrame {
        var cached: PreparedForbiddenTerms?
        return frame(metricKitName: name, uuid: uuid, offset: offset, loaded: loaded, preparedTerms: &cached)
    }

    func frame(image: LoadedImage?, address: UInt64, preparedTerms: inout PreparedForbiddenTerms?) -> HangReportFrame {
        guard let image, image.contains(address) else { return .other }
        return frame(image: image, offset: address - image.base, preparedTerms: &preparedTerms)
    }

    func frame(image: LoadedImage, offset: UInt64, preparedTerms: inout PreparedForbiddenTerms?) -> HangReportFrame {
        guard offset <= Self.maxOffset, owner(path: image.path) != .other,
              let name = sendableName(image.path, preparedTerms: &preparedTerms) else { return .other }
        return HangReportFrame(image: name, uuid: image.uuid, offset: offset)
    }

    func frame(metricKitName name: String?, uuid: String?, offset: UInt64?, loaded: LoadedImage?,
               preparedTerms: inout PreparedForbiddenTerms?) -> HangReportFrame {
        guard let uuid, Self.isUUID(uuid), let offset, offset <= Self.maxOffset else { return .other }
        if let loaded { return frame(image: loaded, offset: offset, preparedTerms: &preparedTerms) }
        guard let name, !name.isEmpty else { return .other }
        let who: Owner = name.utf8.contains(0x2F) ? owner(path: name)
            : Self.ownNamePrefixes.contains { name.hasPrefix($0) } ? .ours
            : systemImageExists(name) ? .apple : .other
        guard who != .other, let sent = sendableName(name, preparedTerms: &preparedTerms) else { return .other }
        return HangReportFrame(image: sent, uuid: validator.uppercasedASCIIHexIfNeeded(uuid), offset: offset)
    }

    /// Who `path` belongs to.
    public func owner(path: String) -> Owner {
        // `/usr/lib/../../Users/x/libhook.dylib` starts with an Apple folder but is not in one.
        guard Self.isPlainAbsolutePath(path) else { return .other }
        if let appBundlePath, path.hasPrefix(appBundlePath) { return .ours }
        if Self.cryptexSystemPrefixes.contains(where: { path.hasPrefix($0) }) { return .apple }
        if Self.notApplePathPrefixes.contains(where: { path.hasPrefix($0) }) { return .other }
        if Self.applePathPrefixes.contains(where: { path.hasPrefix($0) }) { return .apple }
        return .other
    }

    /// Whether `path` is absolute with no empty, `.` or `..` component (dyld reports a path as it
    /// was given, for example through `DYLD_INSERT_LIBRARIES`).
    static func isPlainAbsolutePath(_ path: String) -> Bool {
        HangReportByteValidator().isPlainAbsolutePath(path)
    }

    /// The last path component of `path` when it may be sent, else nil.
    func sendableName(_ path: String) -> String? {
        let validator = self.validator
        func extract(_ buf: UnsafeBufferPointer<UInt8>) -> String? {
            guard let base = buf.baseAddress else { return nil }
            var end = buf.count
            while end > 0 && base[end &- 1] == 0x2F { end &-= 1 }
            guard end > 0 else { return nil }
            var start = end
            while start > 0 && base[start &- 1] != 0x2F { start &-= 1 }
            let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: end &- start)
            guard validator.isValidImageName(utf8: slice) else { return nil }
            guard !validator.containsForbiddenTerm(asciiUTF8: slice, rawTerms: rawForbiddenTerms()) else { return nil }
            if start == 0 && end == buf.count { return path }
            return String(decoding: slice, as: UTF8.self)
        }
        if let fast = path.utf8.withContiguousStorageIfAvailable(extract) { return fast }
        var copy = path
        return copy.withUTF8(extract)
    }

    func sendableName(_ path: String, preparedTerms: inout PreparedForbiddenTerms?) -> String? {
        let validator = self.validator
        func extract(_ buf: UnsafeBufferPointer<UInt8>) -> String? {
            guard let base = buf.baseAddress else { return nil }
            var end = buf.count
            while end > 0 && base[end &- 1] == 0x2F { end &-= 1 }
            guard end > 0 else { return nil }
            var start = end
            while start > 0 && base[start &- 1] != 0x2F { start &-= 1 }
            let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: end &- start)
            guard validator.isValidImageName(utf8: slice) else { return nil }
            let terms: PreparedForbiddenTerms
            if let existing = preparedTerms {
                terms = existing
            } else {
                terms = PreparedForbiddenTerms(rawTerms: rawForbiddenTerms())
                preparedTerms = terms
            }
            guard !terms.containsForbiddenTerm(asciiUTF8: slice) else { return nil }
            if start == 0 && end == buf.count { return path }
            return String(decoding: slice, as: UTF8.self)
        }
        if let fast = path.utf8.withContiguousStorageIfAvailable(extract) { return fast }
        var copy = path
        return copy.withUTF8(extract)
    }

    /// `terms` lowercased, without the short ones and our own words.
    static func normalizedTerms(_ terms: [String]) -> [String] {
        var out: [String] = []
        out.reserveCapacity(terms.count)
        for term in terms {
            let lowered = term.lowercased()
            if lowered.count >= minimumTermLength && !isOwnWord(lowered) {
                out.append(lowered)
            }
        }
        return out
    }

    /// Shorter personal terms are ignored: a three-letter name ("max") would refuse common words.
    static let minimumTermLength = 4

    /// A personal term that is part of our product names or of the report's fixed vocabulary
    /// ("cmux", "nightly", "apple", "stall") says nothing a report does not already say, and must
    /// not refuse every report.
    static func isOwnWord(_ term: String) -> Bool {
        HangReportByteValidator().isOwnWord(term)
    }

    static func isUUID(_ value: String) -> Bool {
        HangReportByteValidator().isUUID(value)
    }

    /// Whether `/System/Library/{Frameworks,PrivateFrameworks}/<name>.framework` exists on disk,
    /// or `/usr/lib/<name>` or `/usr/lib/system/<name>` is in the dyld shared cache or on disk (a
    /// bare name with no slash; anything else is false). Since macOS 11 the system dylibs exist
    /// only in the shared cache, so a disk check alone would make `libdispatch.dylib`,
    /// `libsystem_kernel.dylib` and `libobjc.A.dylib` frames `other` once their UUID is no
    /// longer loaded (after an update).
    public static func systemImageOnDisk(_ name: String) -> Bool {
        guard !name.isEmpty, !name.utf8.contains(0x2F), !name.hasPrefix(".") else { return false }
        let manager = FileManager.default
        if manager.fileExists(atPath: "/System/Library/Frameworks/\(name).framework")
            || manager.fileExists(atPath: "/System/Library/PrivateFrameworks/\(name).framework") {
            return true
        }
        let usrLib = "/usr/lib/\(name)"
        if _dyld_shared_cache_contains_path(usrLib) || manager.fileExists(atPath: usrLib) { return true }
        let usrLibSys = "/usr/lib/system/\(name)"
        return _dyld_shared_cache_contains_path(usrLibSys) || manager.fileExists(atPath: usrLibSys)
    }

    /// The user's short name, the words of their full name and the host name's labels: words a
    /// report must never hold.
    public static func personalTerms() -> [String] {
        let full = NSFullUserName().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        // gethostname, not ProcessInfo.hostName: the latter may wait on a DNS lookup.
        var buffer = [CChar](repeating: 0, count: 256)
        let raw = gethostname(&buffer, buffer.count) == 0
            ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
        let host = raw.split(separator: ".").map(String.init).filter { $0 != "local" }
        return [NSUserName(), NSHomeDirectory()] + full + host
    }
}
