#if canImport(SystemConfiguration)
import Foundation
import SystemConfiguration

/// This Mac's names, read without DNS. `Host.current().localizedName` and
/// `ProcessInfo.hostName` resolve every local name through DNS/mDNS and
/// have blocked the main thread for ~35 s; check-concurrency bans both.
/// It lives in CmuxNextCompat (not CmuxNextApp) so the App target does not grow (SW14).
public struct MacName: Sendable {
    public init() {}

    /// The name a run under PR capture shows for this Mac, the showcase Mac's: a capture slot
    /// (cmuxterm-hq capture-host) names its neutral shell home in `CMUX_CAPTURE_SHELL_HOME`, and
    /// every still it takes goes through a privacy check that refuses the capture host's own name.
    public static let captureName = "Studio Mac"

    /// ``captureName`` when this process runs under PR capture, else nil. Every name this type
    /// gives answers it then (``computerName()``, ``displayName()``, ``hostName()``,
    /// ``linkDeviceName()``), and so do the few readers outside it that ask it first.
    public static let captureOverride: String? = captureOverride(environment: ProcessInfo.processInfo.environment)

    /// ``captureName`` when `environment` names a capture slot's shell home (``captureShellHome(_:isFolder:)``).
    nonisolated static func captureOverride(environment: [String: String],
                                            isFolder: (String) -> Bool = existingFolder) -> String? {
        captureShellHome(environment, isFolder: isFolder) == nil ? nil : captureName
    }

    /// `CMUX_CAPTURE_SHELL_HOME`: the folder a PR capture slot (cmuxterm-hq capture-host) writes neutral shell
    /// startup files into and names in the clone's `LSEnvironment`. Nil unless it is an absolute path to an
    /// existing folder. The one check of "this run is under capture": the app's terminal environment
    /// (`AppEnvironment.captureShellHome`) and this type's names both read it, so they never disagree.
    public nonisolated static func captureShellHome(_ environment: [String: String],
                                                    isFolder: (String) -> Bool = existingFolder) -> String? {
        guard let path = environment["CMUX_CAPTURE_SHELL_HOME"], path.hasPrefix("/"), isFolder(path) else { return nil }
        return path
    }

    /// Whether `path` is an existing folder (a checked stat).
    public nonisolated static func existingFolder(_ path: String) -> Bool {
        var folder: ObjCBool = false
        return FileManager.checked.fileExists(atPath: path, isDirectory: &folder) && folder.boolValue
    }

    /// The user-visible computer name (System Settings > General > Sharing),
    /// from the local configuration store, read off the main actor. Falls
    /// back to the host name, then "Mac".
    public func computerName() async -> String {
        if let name = Self.captureOverride { return name }
        return await Self.resolve {
            SCDynamicStoreCopyComputerName(nil, nil) as String?
        }
    }

    /// The name cmux shows for this Mac: the computer name, unless it is
    /// macOS's default ("Leo's MacBook Pro (3)") and the host name is not,
    /// then the host name ("cosmic-gray"), so machines that kept the default
    /// name are told apart by the name their owner gave them.
    public func displayName() async -> String {
        if let name = Self.captureOverride { return name }
        let computer = await computerName()
        return Self.displayName(computer: computer, localHost: await Self.localHostName(), kernel: kernelHostName())
    }

    /// `displayName()`'s pick from the names already read.
    nonisolated static func displayName(computer: String, localHost: String?, kernel: String) -> String {
        let host = hostName(localHost: localHost, kernel: kernel)
        return isDefaultName(computer) && !host.isEmpty && !isDefaultName(host) ? host : computer
    }

    /// The host name to show from the names already read: the local host
    /// name, else the kernel's.
    nonisolated static func hostName(localHost: String?, kernel: String) -> String {
        guard let localHost else { return kernel }
        let local = trimWhitespaceAndNewlines(localHost)
        return local.isEmpty ? kernel : local
    }

    private nonisolated static let defaultNameRegexes = [
        #"\b(?:MacBook|Mac[ -]?mini|Mac[ -]?Studio|Mac[ -]?Pro|iMac)\b"#,
        #"['’]s Mac(?: \(\d+\))?$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    @inline(__always)
    private nonisolated static func isASCIIWordByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x5F
    }

    @inline(__always)
    private nonisolated static func lowerASCII(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
    }

    private nonisolated static func matchesASCII(_ bytes: UnsafeBufferPointer<UInt8>, at i: Int, _ lower: StaticString) -> Bool {
        lower.withUTF8Buffer { target in
            guard i + target.count <= bytes.count else { return false }
            for k in 0..<target.count {
                if lowerASCII(bytes[i + k]) != target[k] { return false }
            }
            return true
        }
    }

    /// Whether `name` looks like a name macOS made up: one that names the
    /// hardware ("Leo's MacBook Pro (3)", "Leos-Mac-mini-2", "iMac").
    nonisolated static func isDefaultName(_ name: String) -> Bool {
        var copy = name
        let fastResult: Bool? = copy.withUTF8 { bytes in
            let n = bytes.count
            guard n >= 4 else { return false }
            // Pattern 1: \b(?:MacBook|Mac[ -]?mini|Mac[ -]?Studio|Mac[ -]?Pro|iMac)\b (case-insensitive)
            var i = 0
            while i + 4 <= n {
                let b = lowerASCII(bytes[i])
                if b == 0x6D || b == 0x69 {
                    var matchedEnd = -1
                    if b == 0x6D, matchesASCII(bytes, at: i, "mac") {
                        let afterMac = i + 3
                        if matchesASCII(bytes, at: afterMac, "book") {
                            matchedEnd = afterMac + 4
                        } else {
                            let sep = (afterMac < n && (bytes[afterMac] == 0x20 || bytes[afterMac] == 0x2D)) ? 1 : 0
                            let next = afterMac + sep
                            if matchesASCII(bytes, at: next, "mini") { matchedEnd = next + 4 }
                            else if matchesASCII(bytes, at: next, "studio") { matchedEnd = next + 6 }
                            else if matchesASCII(bytes, at: next, "pro") { matchedEnd = next + 3 }
                        }
                    } else if b == 0x69, matchesASCII(bytes, at: i, "imac") {
                        matchedEnd = i + 4
                    }
                    if matchedEnd > i {
                        let beforeNonASCII = i > 0 && bytes[i - 1] >= 0x80
                        let afterNonASCII = matchedEnd < n && bytes[matchedEnd] >= 0x80
                        if beforeNonASCII || afterNonASCII { return nil }
                        let beforeWord = i > 0 && isASCIIWordByte(bytes[i - 1])
                        let afterWord = matchedEnd < n && isASCIIWordByte(bytes[matchedEnd])
                        if !beforeWord && !afterWord { return true }
                    }
                }
                i += 1
            }
            // Pattern 2: ['’]s Mac(?: \(\d+\))?$ (ICU $ matches end or before one trailing \n)
            var end = n
            if end > 0 && bytes[end - 1] == 0x0A { end -= 1 }
            if end >= 6, bytes[end - 1] == 0x29 {
                var p = end - 2
                var digits = 0
                while p >= 0 && bytes[p] >= 0x30 && bytes[p] <= 0x39 { digits += 1; p -= 1 }
                if p >= 0 && bytes[p] >= 0x80 { return nil }
                if digits > 0 && p >= 1 && bytes[p] == 0x28 && bytes[p - 1] == 0x20 {
                    end = p - 1
                }
            }
            if end >= 6, matchesASCII(bytes, at: end - 5, "s mac") {
                let ap = end - 6
                if bytes[ap] == 0x27 { return true }
                if ap >= 2 && bytes[ap - 2] == 0xE2 && bytes[ap - 1] == 0x80 && bytes[ap] == 0x99 { return true }
            }
            return false
        }
        if let fastResult { return fastResult }
        let full = NSRange(name.startIndex..., in: name)
        return defaultNameRegexes.contains { $0.firstMatch(in: name, range: full) != nil }
    }

    private nonisolated static func trimWhitespaceAndNewlines(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        @inline(__always) func isASCIIWS(_ b: UInt8) -> Bool {
            b == 0x20 || (b >= 0x09 && b <= 0x0D)
        }
        while start < end, isASCIIWS(utf8[start]) { start = utf8.index(after: start) }
        while end > start {
            let p = utf8.index(before: end)
            if isASCIIWS(utf8[p]) { end = p } else { break }
        }
        if start < end, utf8[start] >= 0x80 || utf8[utf8.index(before: end)] >= 0x80 {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if start == utf8.startIndex && end == utf8.endIndex { return text }
        return String(decoding: utf8[start..<end], as: UTF8.self)
    }

    /// Runs `read` off the main actor (it may do IPC) and applies the fallbacks.
    @concurrent private static func resolve(_ read: @Sendable () -> String?) async -> String {
        if let name = read().map(trimWhitespaceAndNewlines), !name.isEmpty { return name }
        let host = hostName(localHost: readLocalHostName(), kernel: MacName().kernelHostName())
        return host.isEmpty ? "Mac" : host
    }

    /// This Mac's stable host name: the local (Bonjour) host name its owner
    /// set in Sharing ("cosmic-gray"), else the kernel host name, which DHCP
    /// or reverse DNS can rename ("dhcp-10-0-1-5"). Synchronous callers (the
    /// main actor among them) never wait on configd: this returns the local
    /// host name a read off the main actor cached, and the kernel's until that
    /// read is done. The first call starts the read; `displayName()` renews it.
    public nonisolated func hostName() -> String {
        if let name = Self.captureOverride { return name }
        let (cached, start) = Self.localHost.withLock { state -> (String?, Bool) in
            defer { state.started = true }
            return (state.name, !state.started)
        }
        // task-owner: one off-main configd read that fills the cache, then ends
        if start { Task.detached(priority: .utility) { _ = await Self.localHostName() } }
        return Self.hostName(localHost: cached, kernel: kernelHostName())
    }

    /// The local host name the last read off the main actor found, and
    /// whether `hostName()` has started a read.
    private static let localHost = Mutex<(started: Bool, name: String?)>((false, nil))

    /// The local host name, read off the main actor (it is configd IPC) and
    /// kept for `hostName()`.
    @concurrent static func localHostName() async -> String? {
        readLocalHostName()
    }

    /// Reads the local host name and keeps it for `hostName()`. It waits on
    /// configd, so only off-main code (`@concurrent`) calls it.
    private nonisolated static func readLocalHostName() -> String? {
        let name = SCDynamicStoreCopyLocalHostName(nil) as String?
        localHost.withLock { $0 = (true, name) }
        return name
    }

    /// `cmux-<host>`, as the old app named its Cloud link device (moved from
    /// CloudService). Reads the kernel hostname: `ProcessInfo.hostName`
    /// resolves through DNS and blocked the main thread for 35 s on launch.
    public nonisolated func linkDeviceName() -> String {
        Self.linkDeviceName(host: Self.captureOverride ?? kernelHostName())
    }

    /// `cmux-<host>` for `host`, lowercased, every other character a `-`, at most 40 characters of host.
    nonisolated static func linkDeviceName(host name: String) -> String {
        guard !name.isEmpty else { return "cmux-mac" }
        var out: [UInt8] = []
        out.reserveCapacity(5 + min(40, name.utf8.count))
        out.append(contentsOf: "cmux-".utf8)
        for b in name.utf8 {
            if b >= 0x80 {
                let cleaned = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
                return "cmux-" + String(String(cleaned).prefix(40))
            }
            if out.count < 45 {
                if b >= 0x41 && b <= 0x5A { out.append(b | 0x20) }
                else if (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) { out.append(b) }
                else { out.append(0x2D) }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The kernel host name's first label (`gethostname`: a syscall, no DNS).
    public nonisolated func kernelHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "" }
        let raw = String(cString: buffer)
        return raw.split(separator: ".").first.map(String.init) ?? raw
    }
}
#endif
