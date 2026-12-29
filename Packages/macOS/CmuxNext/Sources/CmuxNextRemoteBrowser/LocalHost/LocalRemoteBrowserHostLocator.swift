public import CmuxNextRemoteView
public import Foundation

// In every configuration: the iPhone host streams the phone's browser tabs from it
// (Release builds bundle it too); the DEBUG "Open Remote Browser Tab" UI stays DEBUG.
/// The host's readiness line, `{"listening":"127.0.0.1:PORT"}`; nil for any
/// other line or a non-loopback address.
public nonisolated struct RemoteBrowserHostListening: Sendable, Equatable {
    public let endpoint: RemoteRdLoopbackEndpoint

    public init?(line: String) {
        let fast: FastParseOutcome = line.utf8.withContiguousStorageIfAvailable { buf -> FastParseOutcome in
            Self.parseListeningFast(buf)
        } ?? {
            let bytes = Array(line.utf8)
            return bytes.withUnsafeBufferPointer { Self.parseListeningFast($0) }
        }()
        switch fast {
        case .matched(let port):
            guard let loopback = RemoteRdLoopbackEndpoint(port: port) else { return nil }
            endpoint = loopback
        case .rejected:
            return nil
        case .fallback:
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let address = object["listening"] as? String,
                  address.hasPrefix("127.0.0.1:"),
                  let port = UInt16(address.dropFirst("127.0.0.1:".count)),
                  let loopback = RemoteRdLoopbackEndpoint(port: port) else { return nil }
            endpoint = loopback
        }
    }

    private enum FastParseOutcome {
        case matched(UInt16)
        case rejected
        case fallback
    }

    private static func parseListeningFast(_ buf: UnsafeBufferPointer<UInt8>) -> FastParseOutcome {
        let count = buf.count
        var i = 0
        @inline(__always) func isWS(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
        while i < count && isWS(buf[i]) { i += 1 }
        guard i < count, buf[i] == 0x7B else { return .rejected } // '{'
        i += 1
        while i < count && isWS(buf[i]) { i += 1 }
        if i < count && buf[i] == 0x7D {
            i += 1
            while i < count && isWS(buf[i]) { i += 1 }
            return i == count ? .rejected : .fallback
        }
        var foundPort: UInt16?
        var seenListening = false
        while i < count {
            guard buf[i] == 0x22 else { return .fallback }
            let kStart = i + 1
            var kEnd = kStart
            while kEnd < count {
                let c = buf[kEnd]
                if c == 0x5C || c < 0x20 { return .fallback }
                if c == 0x22 { break }
                kEnd += 1
            }
            guard kEnd < count else { return .fallback }
            let isListening = (kEnd - kStart == 9)
                && buf[kStart] == 0x6C && buf[kStart + 1] == 0x69 && buf[kStart + 2] == 0x73
                && buf[kStart + 3] == 0x74 && buf[kStart + 4] == 0x65 && buf[kStart + 5] == 0x6E
                && buf[kStart + 6] == 0x69 && buf[kStart + 7] == 0x6E && buf[kStart + 8] == 0x67
            i = kEnd + 1
            while i < count && isWS(buf[i]) { i += 1 }
            guard i < count, buf[i] == 0x3A else { return .fallback }
            i += 1
            while i < count && isWS(buf[i]) { i += 1 }
            guard i < count, buf[i] == 0x22 else { return .fallback }
            let vStart = i + 1
            var vEnd = vStart
            while vEnd < count {
                let c = buf[vEnd]
                if c == 0x5C || c < 0x20 { return .fallback }
                if c == 0x22 { break }
                vEnd += 1
            }
            guard vEnd < count else { return .fallback }
            if isListening {
                if seenListening { return .fallback }
                seenListening = true
                foundPort = parseLoopbackPort(buf, start: vStart, end: vEnd)
            }
            i = vEnd + 1
            while i < count && isWS(buf[i]) { i += 1 }
            guard i < count else { return .fallback }
            if buf[i] == 0x2C { i += 1; while i < count && isWS(buf[i]) { i += 1 }; continue }
            guard buf[i] == 0x7D else { return .fallback }
            i += 1
            while i < count && isWS(buf[i]) { i += 1 }
            guard i == count else { return .fallback }
            return foundPort.map(FastParseOutcome.matched) ?? .rejected
        }
        return .fallback
    }

    private static func parseLoopbackPort(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> UInt16? {
        // Must start with "127.0.0.1:" (10 bytes) followed by at least 1 ASCII digit.
        guard end - start > 10,
              buf[start] == 0x31, buf[start + 1] == 0x32, buf[start + 2] == 0x37, buf[start + 3] == 0x2E,
              buf[start + 4] == 0x30, buf[start + 5] == 0x2E, buf[start + 6] == 0x30, buf[start + 7] == 0x2E,
              buf[start + 8] == 0x31, buf[start + 9] == 0x3A else { return nil }
        var acc: UInt32 = 0
        var i = start + 10
        while i < end {
            let d = buf[i] &- 0x30
            guard d < 10 else { return nil }
            acc = acc &* 10 &+ UInt32(d)
            guard acc <= 65535 else { return nil }
            i += 1
        }
        return UInt16(acc)
    }
}

/// Finds the remote browser host: `CMUX_NEXT_RB_HOST` (a host `.app` or its
/// executable), else the host app this build bundles at
/// `Contents/Helpers/cmux-remote-browser-host.app`. The host must run from an
/// app bundle: CEF loads its framework and helper apps relative to it
/// (scripts/cmux-next/bundle-remote-browser-host.sh makes that layout).
public nonisolated struct LocalRemoteBrowserHostLocator: Sendable {
    public static let environmentKey = "CMUX_NEXT_RB_HOST"
    public static let bundledAppPath = "Contents/Helpers/cmux-remote-browser-host.app"
    public static let executableName = "cmux-remote-browser-host"

    public let environment: [String: String]
    public let appBundle: URL

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, appBundle: URL = Bundle.main.bundleURL) {
        self.environment = environment
        self.appBundle = appBundle
    }

    /// The candidates in order (the override first).
    public var candidates: [URL] {
        let override = environment[Self.environmentKey].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        return [override, appBundle.appending(path: Self.bundledAppPath)].compactMap { $0 }.map(Self.executable(in:))
    }

    /// The first candidate that is an executable file.
    public func executable() -> URL? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// A host `.app` names its executable; any other path is the executable.
    static func executable(in url: URL) -> URL {
        url.pathExtension == "app" ? url.appending(path: "Contents/MacOS/\(executableName)") : url
    }
}
