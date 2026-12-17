import CmuxNextCompat
import Darwin
public import Foundation

/// cmux's own code: what this app's developer signed, or, for a build signed on this Mac (ad hoc), the very code in
/// this app's bundle.
public struct ControlOwnCode: Sendable {
    /// The app's developer team; nil for a build signed ad hoc.
    public var teamID: String?
    /// For an ad hoc build: the code hashes of the executables in its bundle (the terminal host copies outside the
    /// bundle are the same code).
    public var cdhashes: Set<String>
    /// Signing identifiers of cmux's own programs that act for whoever ran them: the multi-call `cmux` binary (the
    /// CLI, `cmux mcp serve`, acpmux, and the daemons launchd keeps). A walk passes them to their parent.
    public var actsForParent: Set<String>
    /// Signing identifiers of the terminal hosts: what runs under one was typed or started in a cmux terminal.
    public var terminalHosts: Set<String>

    public init(teamID: String?, cdhashes: Set<String> = [], actsForParent: Set<String> = Self.multiCallIdentifiers,
                terminalHosts: Set<String> = Self.terminalHostIdentifiers) {
        self.teamID = teamID
        self.cdhashes = cdhashes
        self.actsForParent = actsForParent
        self.terminalHosts = terminalHosts
    }

    /// The bundled multi-call binary's identifiers (`bin/cmux`, and its links `cmux-tui`, `acpmux`, ...).
    public static let multiCallIdentifiers: Set<String> = ["cmux", "cmux-tui", "acpmux"]
    /// The terminal hosts' identifiers.
    public static let terminalHostIdentifiers: Set<String> = ["cmux-holder", "cmux-tui-host"]

    public func owns(_ signature: ControlCodeSignature) -> Bool {
        if let teamID { return signature.teamID == teamID }
        return cdhashes.contains(signature.cdhash)
    }

    /// Whether code this app owns (``owns(_:)``), at `path`, is the multi-call binary, which acts for its parent.
    public func actsForParent(_ signature: ControlCodeSignature, path: String) -> Bool {
        Self.names(signature, path: path).contains { actsForParent.contains($0) }
    }

    /// Whether code this app owns (``owns(_:)``), at `path`, is a terminal host.
    public func isTerminalHost(_ signature: ControlCodeSignature, path: String) -> Bool {
        Self.names(signature, path: path).contains { terminalHosts.contains($0) }
    }

    /// The names one of cmux's own programs goes by: its signing identifier as a program name, and its file name. A
    /// release build signs a bundled binary by its file name (`cmux`, `cmux-holder`); a build signed ad hoc keeps the
    /// identifier the linker gave it, `<crate>-<16 hex>` with underscores (`cmux_tui-93adc3ed60a2b205`), and the
    /// multi-call binary's file (`bin/cmux`) is named for none of its crates.
    static func names(_ signature: ControlCodeSignature, path: String) -> [String] {
        [programName(signature.identifier), String(path.split(separator: "/").last ?? "")]
    }

    /// `cmux_tui-93adc3ed60a2b205` -> `cmux-tui`; a name with no linker suffix stays as it is.
    static func programName(_ identifier: String) -> String {
        var parts = identifier.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count > 1, let last = parts.last, last.count == 16, last.allSatisfy(\.isHexDigit) { parts = Array(parts.dropLast()) }
        return parts.joined(separator: "-").replacingOccurrences(of: "_", with: "-")
    }

    /// This app's own code: its team when the running app has one, else the code in its bundle.
    public static func running(bundle: Bundle, reader: ControlCodeSignatureReader = .system) -> ControlOwnCode {
        if case .success(let own) = reader.process(getpid()), let team = own.teamID { return ControlOwnCode(teamID: team) }
        return ControlOwnCode(teamID: nil, cdhashes: Set(bundleExecutables(bundle).compactMap(ControlCodeCheck.cdhash(ofFile:))))
    }

    /// ``running(bundle:reader:)``, read once on first use.
    public static func lazy(bundle: Bundle) -> @Sendable () -> ControlOwnCode {
        let path = bundle.bundlePath
        let cache = Mutex<ControlOwnCode?>(nil)
        return {
            if let read = cache.withLock({ $0 }) { return read }
            let read = running(bundle: Bundle(path: path) ?? .main)
            cache.withLock { $0 = read }
            return read
        }
    }

    /// Every executable in `bundle`: its own, the bundled binaries, and those of the apps it carries.
    static func bundleExecutables(_ bundle: Bundle) -> [String] {
        let contents = bundle.bundleURL.appendingPathComponent("Contents")
        let manager = FileManager.default
        var found: [String] = []
        for folder in ["MacOS", "Resources/bin"] {
            let url = contents.appendingPathComponent(folder)
            for name in (try? manager.contentsOfDirectory(atPath: url.path)) ?? [] { found.append(url.appendingPathComponent(name).path) }
        }
        for folder in ["Library", "Frameworks"] {
            let url = contents.appendingPathComponent(folder)
            guard let walk = manager.enumerator(at: url, includingPropertiesForKeys: nil) else { continue }
            for case let item as URL in walk where item.deletingLastPathComponent().lastPathComponent == "MacOS" {
                found.append(item.path)
            }
        }
        return found.filter { manager.isExecutableFile(atPath: $0) }
    }
}
