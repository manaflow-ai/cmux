#if DEBUG
public import CmuxNextCompat
import CryptoKit
public import Foundation

/// The DEV-only store for future remote-layer helper packages. The store has no UI or control-socket surface.
/// Release builds do not compile this file.
public nonisolated struct RemoteLayerHelperStore: Sendable {
    /// The manifest published beside a helper package. JSON uses the snake_case keys documented in STORE.md.
    public nonisolated struct Manifest: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var developerTeamID: String
        public var version: String
        public var downloadURL: URL
        public var sha256: String
        public var notarized: Bool

        enum CodingKeys: String, CodingKey {
            case id, name, version, sha256, notarized
            case developerTeamID = "developer_team_id"
            case downloadURL = "download_url"
        }

        public init(id: String, name: String, developerTeamID: String, version: String, downloadURL: URL,
                    sha256: String, notarized: Bool) {
            self.id = id
            self.name = name
            self.developerTeamID = developerTeamID
            self.version = version
            self.downloadURL = downloadURL
            self.sha256 = sha256
            self.notarized = notarized
        }

        /// Decodes and validates a manifest before it is used for a package.
        public static func decode(_ data: Data) throws -> Manifest {
            try JSONDecoder().decode(Manifest.self, from: data).validated()
        }

        /// Returns this manifest when all values are safe for a store path and comparison.
        public func validated() throws -> Manifest {
            guard RemoteLayerHelperStore.isPlainID(id), !name.isEmpty, name.count <= 128 else { throw Failure.invalidManifest("id or name") }
            guard RemoteLayerHelperStore.isTeamID(developerTeamID) else { throw Failure.invalidManifest("developer_team_id") }
            guard RemoteLayerHelperStore.isVersion(version) else { throw Failure.invalidManifest("version") }
            guard RemoteLayerHelperStore.isHTTPS(downloadURL) else { throw Failure.invalidManifest("download_url") }
            guard sha256.count == 64, sha256.allSatisfy(RemoteLayerHelperStore.isLowerHex(_:)) else { throw Failure.invalidManifest("sha256") }
            return self
        }
    }

    /// The metadata read from an app bundle after its code signature has been checked.
    public nonisolated struct SignatureInspection: Sendable {
        public var teamID: String?
        public var access: String?
        public var background: Bool?
        public var storeID: String?
        public var version: String?
        public var minimumCmuxVersion: String?

        public init(teamID: String?, access: String?, background: Bool?, storeID: String?, version: String?,
                    minimumCmuxVersion: String?) {
            self.teamID = teamID
            self.access = access
            self.background = background
            self.storeID = storeID
            self.version = version
            self.minimumCmuxVersion = minimumCmuxVersion
        }
    }

    /// Outside operations are injectable so package tests do not need a signed fixture or a network.
    public nonisolated struct Operations: Sendable {
        public var inspect: @Sendable (URL) throws -> SignatureInspection
        public var copy: @Sendable (URL, URL) throws -> Void

        public init(inspect: @escaping @Sendable (URL) throws -> SignatureInspection,
                    copy: @escaping @Sendable (URL, URL) throws -> Void = { source, destination in
                        try FileManager.checked.copyItem(at: source, to: destination)
                    }) {
            self.inspect = inspect
            self.copy = copy
        }

        public static var system: Operations {
            Operations(inspect: { url in
                guard url.pathExtension == "app", let bundle = Bundle(url: url), let info = bundle.infoDictionary,
                      case .success(let code) = RemoteLayerCode.file(url.path), code.filesAreIntact() else {
                    throw Failure.signatureInvalid
                }
                let background = (info["CMUXHelperBackground"] as? NSNumber)?.boolValue
                return SignatureInspection(teamID: code.signer.teamID,
                                           access: info["CMUXHelperAccess"] as? String,
                                           background: background,
                                           storeID: info["CMUXHelperStoreID"] as? String,
                                           version: info["CMUXHelperVersion"] as? String,
                                           minimumCmuxVersion: info["CMUXHelperMinimumCmuxVersion"] as? String)
            })
        }
    }

    /// A helper that passed all package, metadata, signature and revocation checks.
    public nonisolated struct Installed: Equatable, Sendable {
        public let manifest: Manifest
        public let appURL: URL

        public init(manifest: Manifest, appURL: URL) {
            self.manifest = manifest
            self.appURL = appURL
        }
    }

    /// A revocation can disable one version or every version of an id. A matching entry always wins over a valid signature.
    public nonisolated struct Revocation: Codable, Equatable, Sendable {
        public var id: String
        public var version: String?
        public var sha256: String?

        public init(id: String, version: String? = nil, sha256: String? = nil) {
            self.id = id
            self.version = version
            self.sha256 = sha256
        }
    }

    public nonisolated enum Failure: Error, Equatable, Sendable {
        case invalidManifest(String)
        case invalidPackage
        case checksumMismatch(expected: String, actual: String)
        case signatureInvalid
        case teamMismatch(expected: String, actual: String?)
        case metadataMismatch(String)
        case minimumVersion(required: String, current: String)
        case notNotarized
        case revoked
        case notFound
        case invalidRevocationList
        case filesystem(String)
    }

    public let root: URL
    public let currentCmuxVersion: String
    private let operations: Operations
    private let revocationFileName = "revocations.json"

    public init(root: URL, currentCmuxVersion: String, operations: Operations = .system) {
        self.root = root
        self.currentCmuxVersion = currentCmuxVersion
        self.operations = operations
    }

    /// The managed folder under NEXT's Application Support state.
    public static func defaultRoot(applicationSupport: URL, bundleIdentifier: String) -> URL {
        NextSupport(applicationSupport: applicationSupport).bundleFolder(bundleID: bundleIdentifier)
            .appendingPathComponent("helpers", isDirectory: true)
    }

    /// Verifies a downloaded `.app` bundle without installing it.
    public func verify(manifest: Manifest, package: URL) throws -> Installed {
        _ = try manifest.validated()
        guard package.pathExtension == "app", Self.isDirectory(package) else { throw Failure.invalidPackage }
        if try isRevoked(manifest) { throw Failure.revoked }
        let actual = try Self.sha256(of: package)
        guard actual == manifest.sha256 else { throw Failure.checksumMismatch(expected: manifest.sha256, actual: actual) }
        let inspected: SignatureInspection
        do { inspected = try operations.inspect(package) } catch let failure as Failure { throw failure } catch {
            throw Failure.signatureInvalid
        }
        guard inspected.teamID == manifest.developerTeamID else {
            throw Failure.teamMismatch(expected: manifest.developerTeamID, actual: inspected.teamID)
        }
        guard manifest.notarized else { throw Failure.notNotarized }
        try checkMetadata(inspected, manifest: manifest)
        return Installed(manifest: manifest, appURL: package)
    }

    /// Verifies the managed copy for `id` and returns its path. A revoked copy remains on disk but is disabled.
    public func verify(id: String) throws -> Installed {
        guard Self.isPlainID(id) else { throw Failure.notFound }
        let folder = root.appendingPathComponent(id, isDirectory: true)
        guard let versions = try? FileManager.checked.contentsOfDirectory(atPath: folder.path),
              let version = versions.sorted().last else {
            throw Failure.notFound
        }
        let directory = folder.appendingPathComponent(version, isDirectory: true)
        let manifestURL = directory.appending(path: "manifest.json", directoryHint: .notDirectory)
        let appURL = directory.appending(path: "helper.app", directoryHint: .isDirectory)
        guard let data = try? Data(blockingContentsOf: manifestURL), let manifest = try? Manifest.decode(data), manifest.id == id,
              Self.isDirectory(appURL) else { throw Failure.notFound }
        return try verify(manifest: manifest, package: appURL)
    }

    /// Verifies a package, then atomically replaces its versioned managed copy.
    public func install(manifest: Manifest, package: URL) throws -> Installed {
        let verified = try verify(manifest: manifest, package: package)
        let versionFolder = root.appendingPathComponent(manifest.id, isDirectory: true)
            .appendingPathComponent(manifest.version, isDirectory: true)
        let parent = versionFolder.deletingLastPathComponent()
        do {
            try FileManager.checked.createDirectory(at: parent, withIntermediateDirectories: true)
            let staging = parent.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
            try FileManager.checked.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? FileManager.checked.removeItem(at: staging) }
            let copy = staging.appendingPathComponent("helper.app", isDirectory: true)
            try operations.copy(package, copy)
            _ = try verify(manifest: manifest, package: copy)
            let encoded = try JSONEncoder.sorted.encode(manifest)
            try encoded.blockingWrite(to: staging.appending(path: "manifest.json", directoryHint: .notDirectory), options: .atomic)
            if FileManager.checked.fileExists(atPath: versionFolder.path) { try FileManager.checked.removeItem(at: versionFolder) }
            try FileManager.checked.moveItem(at: staging, to: versionFolder)
        } catch let failure as Failure { throw failure } catch {
            throw Failure.filesystem(error.localizedDescription)
        }
        return Installed(manifest: verified.manifest, appURL: versionFolder.appending(path: "helper.app", directoryHint: .isDirectory))
    }

    /// Adds a revocation entry. Verification reads the list for every call, so a newly revoked helper is disabled immediately.
    public func revoke(_ revocation: Revocation) throws {
        guard Self.isPlainID(revocation.id), revocation.version.map(Self.isVersion) ?? true,
              revocation.sha256.map({ $0.count == 64 && $0.allSatisfy(Self.isLowerHex(_:)) }) ?? true else {
            throw Failure.invalidManifest("revocation")
        }
        var entries = try loadRevocations()
        if !entries.contains(revocation) { entries.append(revocation) }
        do {
            try FileManager.checked.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder.sorted.encode(entries).blockingWrite(to: root.appending(path: revocationFileName, directoryHint: .notDirectory), options: .atomic)
        } catch { throw Failure.filesystem(error.localizedDescription) }
    }

    public func isRevoked(_ manifest: Manifest) throws -> Bool {
        try loadRevocations().contains { entry in
            entry.id == manifest.id && (entry.version == nil || entry.version == manifest.version)
                && (entry.sha256 == nil || entry.sha256 == manifest.sha256)
        }
    }

    /// Canonical SHA-256 for a helper bundle. Each sorted regular file contributes its relative path, a NUL, and bytes.
    public static func sha256(of package: URL) throws -> String {
        guard package.pathExtension == "app", isDirectory(package) else { throw Failure.invalidPackage }
        let packageURL = package.standardizedFileURL
        let packagePath = packageURL.path
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.checked.enumerator(at: packageURL, includingPropertiesForKeys: keys) else {
            throw Failure.invalidPackage
        }
        var files: [(relativePath: String, url: URL)] = []
        for case let url as URL in enumerator {
            let values = try url.blockingResourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true { throw Failure.invalidPackage }
            if values.isRegularFile == true {
                let filePath = url.standardizedFileURL.path
                guard filePath.hasPrefix(packagePath + "/") else { throw Failure.invalidPackage }
                files.append((String(filePath.dropFirst(packagePath.count + 1)), url))
            }
        }
        files.sort { $0.relativePath < $1.relativePath }
        var hasher = SHA256()
        for file in files {
            hasher.update(data: Data(file.relativePath.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: try Data(blockingContentsOf: file.url, options: .mappedIfSafe))
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func checkMetadata(_ inspected: SignatureInspection, manifest: Manifest) throws {
        guard inspected.access == "none" || inspected.access == "see" || inspected.access == "control" else {
            throw Failure.metadataMismatch("CMUXHelperAccess")
        }
        guard inspected.background != nil, inspected.storeID == manifest.id, inspected.version == manifest.version else {
            throw Failure.metadataMismatch("store id, version or background")
        }
        guard let minimum = inspected.minimumCmuxVersion, Self.compareVersion(currentCmuxVersion, minimum) != .orderedAscending else {
            throw Failure.minimumVersion(required: inspected.minimumCmuxVersion ?? "", current: currentCmuxVersion)
        }
    }

    private func loadRevocations() throws -> [Revocation] {
        let file = root.appending(path: revocationFileName, directoryHint: .notDirectory)
        guard FileManager.checked.fileExists(atPath: file.path) else { return [] }
        guard let data = try? Data(blockingContentsOf: file), let values = try? JSONDecoder().decode([Revocation].self, from: data) else {
            throw Failure.invalidRevocationList
        }
        return values
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.checked.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    private static func isPlainID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 255 && value.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ".-_".unicodeScalars.contains($0))
        }
    }

    private static func isTeamID(_ value: String) -> Bool {
        (1...20).contains(value.count) && value.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.uppercaseLetters.contains($0) || CharacterSet.decimalDigits.contains($0)) }
    }

    private static func isVersion(_ value: String) -> Bool {
        !value.isEmpty && value.split(separator: ".").allSatisfy { !$0.isEmpty && Int($0) != nil }
    }

    private static func isHTTPS(_ url: URL) -> Bool { url.scheme?.lowercased() == "https" && url.host() != nil }

    private static func isLowerHex(_ character: Character) -> Bool {
        ("0"..."9").contains(character) || ("a"..."f").contains(character)
    }

    private static func compareVersion(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let right = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}

private extension JSONEncoder {
    nonisolated static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }
}
#endif
