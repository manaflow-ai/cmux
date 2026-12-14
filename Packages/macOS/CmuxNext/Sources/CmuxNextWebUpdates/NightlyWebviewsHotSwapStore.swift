import CmuxNextCompat
import CmuxNextUpdater
public import Foundation

/// Active hot-swapped nightly metadata persisted beside the verified overlay store.
nonisolated public struct NightlyHotSwappedBuildMetadata: Sendable, Equatable, Codable {
    public static let currentSchema = 1

    public var schema: Int
    public var baseAppBuild: String
    public var activeBuild: String
    public var activeCommit: String?
    public var webviewsSHA256: String
    public var overlayDirectoryName: String
    public var appliedAt: Date

    nonisolated enum CodingKeys: String, CodingKey {
        case schema
        case baseAppBuild = "base_app_build"
        case activeBuild = "active_build"
        case activeCommit = "active_commit"
        case webviewsSHA256 = "webviews_sha256"
        case overlayDirectoryName = "overlay_directory_name"
        case appliedAt = "applied_at"
    }

    public init(
        schema: Int = NightlyHotSwappedBuildMetadata.currentSchema,
        baseAppBuild: String,
        activeBuild: String,
        activeCommit: String? = nil,
        webviewsSHA256: String,
        overlayDirectoryName: String,
        appliedAt: Date = Date()
    ) {
        self.schema = schema
        self.baseAppBuild = baseAppBuild
        self.activeBuild = activeBuild
        self.activeCommit = activeCommit
        self.webviewsSHA256 = webviewsSHA256
        self.overlayDirectoryName = overlayDirectoryName
        self.appliedAt = appliedAt
    }
}

/// Errors raised while atomically staging verified webviews from an incoming `.app` bundle.
nonisolated public enum NightlyHotSwapStageError: Error, Equatable, Sendable {
    case missingAppBundle(String)
    case missingWebviewsOutput(String)
    case symlinkNotAllowed(String)
    case abiMismatch(expected: Int, found: Int?)
    case ioFailed(String)
}

/// Atomic APFS-friendly overlay store for verified `webviews_only` nightly hot-swaps.
///
/// Layout under `base`:
/// - `active-build.json`: currently active hot-swapped build metadata (deleted on rollback).
/// - `overlays.noindex/<key>/`: verified webviews trees in ``WebUpdateTree`` canonical layout so
///   ``WebBundleOverlay`` serves them directly without modifying the signed `.app` bundle.
///
/// Every method performs blocking filesystem I/O; call off the main actor.
nonisolated public struct NightlyWebviewsHotSwapStore: Sendable {
    /// Maps each bundled webviews folder inside a built `.app` to its canonical ``WebUpdateTree`` path.
    nonisolated struct OutputMapping: Sendable {
        let bundleRelativePath: String
        let overlayRelativePath: String
        let required: Bool
    }

    static let mappings: [OutputMapping] = [
        OutputMapping(
            bundleRelativePath: "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages",
            overlayRelativePath: WebUpdateTree.pagesOutput,
            required: true
        ),
        OutputMapping(
            bundleRelativePath: "Contents/Resources/CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane",
            overlayRelativePath: WebUpdateTree.agentPaneOutput,
            required: false
        ),
        OutputMapping(
            bundleRelativePath: "Contents/Resources/CmuxNext_CmuxNextAgentActivity.bundle/Contents/Resources/agent-activity",
            overlayRelativePath: WebUpdateTree.agentActivityOutput,
            required: false
        ),
        OutputMapping(
            bundleRelativePath: "Contents/Resources/markdown-viewer/webviews-app",
            overlayRelativePath: WebUpdateTree.webviewsAppOutput,
            required: false
        ),
    ]

    public let base: URL

    public init(base: URL) {
        self.base = base
    }

    public static func standard(bundleIdentifier: String?) -> NightlyWebviewsHotSwapStore? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let appDir = support.appending(path: bundleIdentifier ?? "cmux-next", directoryHint: .isDirectory)
        return NightlyWebviewsHotSwapStore(base: appDir.appending(path: "nightly-hotswap", directoryHint: .isDirectory))
    }

    var overlaysRoot: URL { base.appending(path: "overlays.noindex", directoryHint: .isDirectory) }
    var activeMetadataFile: URL { base.appending(path: "active-build.json", directoryHint: .notDirectory) }

    public func overlayURL(named key: String) -> URL {
        overlaysRoot.appending(path: key, directoryHint: .isDirectory)
    }

    public func readActiveMetadata() -> NightlyHotSwappedBuildMetadata? {
        guard let data = try? Data(blockingContentsOf: activeMetadataFile),
              let metadata = try? JSONDecoder().decode(NightlyHotSwappedBuildMetadata.self, from: data),
              metadata.schema == NightlyHotSwappedBuildMetadata.currentSchema
        else { return nil }
        return metadata
    }

    public func writeActiveMetadata(_ metadata: NightlyHotSwappedBuildMetadata) throws {
        try FileManager.checked.createDirectory(at: base, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(metadata).blockingWrite(to: activeMetadataFile, options: .atomic)
    }

    public func clearActiveMetadata() {
        try? FileManager.checked.removeItem(at: activeMetadataFile)
    }

    /// Clones webviews from a signature-verified staged `.app` bundle into a staging directory,
    /// rejects symlinks and ABI mismatches, and atomically swaps the directory into `overlays.noindex/`.
    public func stage(
        fromVerifiedAppBundle appURL: URL,
        incomingBuild: String,
        webviewsSHA256: String,
        expectedABI: Int
    ) throws -> (overlayURL: URL, overlayName: String) {
        var isDir: ObjCBool = false
        guard FileManager.checked.fileExists(atPath: appURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw NightlyHotSwapStageError.missingAppBundle(appURL.path)
        }

        let key = Self.overlayDirectoryName(build: incomingBuild, sha256: webviewsSHA256)
        let staging = base.appending(path: "staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.checked.removeItem(at: staging) }

        do {
            try FileManager.checked.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            throw NightlyHotSwapStageError.ioFailed("create staging directory: \(error.localizedDescription)")
        }

        for mapping in Self.mappings {
            let source = appURL.appending(path: mapping.bundleRelativePath, directoryHint: .isDirectory)
            guard let sourceType = Self.fileType(at: source) else {
                if mapping.required {
                    throw NightlyHotSwapStageError.missingWebviewsOutput(mapping.bundleRelativePath)
                }
                continue
            }
            if sourceType == .typeSymbolicLink {
                throw NightlyHotSwapStageError.symlinkNotAllowed(mapping.bundleRelativePath)
            }
            guard sourceType == .typeDirectory else {
                throw NightlyHotSwapStageError.missingWebviewsOutput(mapping.bundleRelativePath)
            }
            try Self.rejectSymlinks(under: source, relativePrefix: mapping.bundleRelativePath)

            let dest = staging.appending(path: mapping.overlayRelativePath, directoryHint: .isDirectory)
            do {
                try FileManager.checked.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                // On APFS, copyItem uses clonefile(2) copy-on-write when on the same volume.
                try FileManager.checked.copyItem(at: source, to: dest)
            } catch {
                throw NightlyHotSwapStageError.ioFailed("stage \(mapping.overlayRelativePath): \(error.localizedDescription)")
            }
        }

        let stagedABI = Self.readABI(inPages: staging.appending(path: WebUpdateTree.pagesOutput, directoryHint: .isDirectory))
        guard stagedABI == expectedABI else {
            throw NightlyHotSwapStageError.abiMismatch(expected: expectedABI, found: stagedABI)
        }

        let destination = overlayURL(named: key)
        do {
            try FileManager.checked.createDirectory(at: overlaysRoot, withIntermediateDirectories: true)
            if FileManager.checked.fileExists(atPath: destination.path) {
                _ = try FileManager.checked.replaceItemAt(destination, withItemAt: staging)
            } else {
                try FileManager.checked.moveItem(at: staging, to: destination)
            }
        } catch {
            throw NightlyHotSwapStageError.ioFailed("atomic swap into overlays.noindex: \(error.localizedDescription)")
        }

        return (destination.standardizedFileURL, key)
    }

    /// Removes stale overlays not in `keepingOverlayNames` and any leftover `staging-*` folders.
    public func prune(keepingOverlayNames keep: Set<String>) {
        for name in (try? FileManager.checked.contentsOfDirectory(atPath: overlaysRoot.path)) ?? [] where !keep.contains(name) {
            try? FileManager.checked.removeItem(at: overlaysRoot.appending(path: name, directoryHint: .isDirectory))
        }
        for name in (try? FileManager.checked.contentsOfDirectory(atPath: base.path)) ?? [] where name.hasPrefix("staging-") {
            try? FileManager.checked.removeItem(at: base.appending(path: name, directoryHint: .isDirectory))
        }
    }

    static func overlayDirectoryName(build: String, sha256: String) -> String {
        let safeBuild = build.map { ($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".")) ? $0 : "_" }
        let buildPart = safeBuild.isEmpty ? "build" : String(safeBuild)
        let shaPart = String(sha256.prefix(16))
        return shaPart.isEmpty ? buildPart : "\(buildPart)-\(shaPart)"
    }

    private static func fileType(at url: URL) -> FileAttributeType? {
        (try? FileManager.checked.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    private static func rejectSymlinks(under dir: URL, relativePrefix: String) throws {
        let names = (try? FileManager.checked.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names {
            let rel = "\(relativePrefix)/\(name)"
            let child = dir.appending(path: name, directoryHint: .notDirectory)
            guard let kind = fileType(at: child) else { continue }
            if kind == .typeSymbolicLink {
                throw NightlyHotSwapStageError.symlinkNotAllowed(rel)
            }
            if kind == .typeDirectory {
                try rejectSymlinks(under: dir.appending(path: name, directoryHint: .isDirectory), relativePrefix: rel)
            }
        }
    }

    private static func readABI(inPages pages: URL) -> Int? {
        nonisolated struct ABIFile: Decodable { var abi: Int }
        let file = pages.appending(path: "web-abi.json", directoryHint: .notDirectory)
        guard let data = try? Data(blockingContentsOf: file) else { return nil }
        return (try? JSONDecoder().decode(ABIFile.self, from: data))?.abi
    }
}
