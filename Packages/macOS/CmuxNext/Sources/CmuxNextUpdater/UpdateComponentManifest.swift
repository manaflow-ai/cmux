import CmuxNextCompat
public import Foundation

/// Deterministic SHA-256 digests of the three runtime layers inside a built cmux NEXT `.app`
/// bundle, used to classify whether an incoming verified nightly release requires a full app
/// restart or only updates hot-swappable layers (webviews and/or the `acpmux` daemon).
///
/// The canonical hashing framing matches `scripts/cmux-next/component-hash-manifest.py` byte-for-byte.
nonisolated public struct UpdateComponentManifest: Sendable, Equatable, Codable {
    public static let currentSchema = 1
    public static let bundleRelativePath = "Contents/Resources/cmux-component-manifest.json"

    /// Errors raised while hashing an `.app` bundle into an ``UpdateComponentManifest``.
    nonisolated public enum ManifestError: Error, Equatable, Sendable {
        case bundleNotFound(String)
        case symlinkNotAllowed(String)
        case symlinkEscape(String)
        case unexpectedFileType(String)
    }

    public var schema: Int
    public var build: String?
    public var commit: String?
    public var nativeAppSHA256: String
    public var webviewsBundleSHA256: String
    public var acpmuxBinSHA256: String

    nonisolated enum CodingKeys: String, CodingKey {
        case schema, build, commit
        case nativeAppSHA256 = "native_app_sha256"
        case webviewsBundleSHA256 = "webviews_bundle_sha256"
        case acpmuxBinSHA256 = "acpmux_bin_sha256"
    }

    public init(
        schema: Int = UpdateComponentManifest.currentSchema,
        build: String? = nil,
        commit: String? = nil,
        nativeAppSHA256: String,
        webviewsBundleSHA256: String,
        acpmuxBinSHA256: String
    ) {
        self.schema = schema
        self.build = build
        self.commit = commit
        self.nativeAppSHA256 = nativeAppSHA256
        self.webviewsBundleSHA256 = webviewsBundleSHA256
        self.acpmuxBinSHA256 = acpmuxBinSHA256
    }

    /// Whether the schema is supported and all three SHA-256 digests are 64 lowercase hex digits.
    public var hasValidDigests: Bool {
        schema == Self.currentSchema
            && Self.isHex64(nativeAppSHA256)
            && Self.isHex64(webviewsBundleSHA256)
            && Self.isHex64(acpmuxBinSHA256)
    }

    /// Reads an embedded `cmux-component-manifest.json` from `appURL`, if present and valid.
    public static func read(fromAppBundle appURL: URL) -> UpdateComponentManifest? {
        let manifestURL = appURL.appending(path: bundleRelativePath, directoryHint: .notDirectory)
        guard let data = try? Data(blockingContentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(UpdateComponentManifest.self, from: data),
              manifest.hasValidDigests
        else { return nil }
        return manifest
    }

    /// Returns the embedded manifest when present and valid, else computes it directly from `appURL`.
    /// Blocking filesystem reads: call off the main actor.
    public static func resolve(forAppBundle appURL: URL) -> UpdateComponentManifest? {
        if let embedded = read(fromAppBundle: appURL) { return embedded }
        return try? compute(forAppBundle: appURL)
    }

    /// Computes a deterministic component manifest directly from a built `.app` bundle on disk.
    /// Blocking filesystem reads: call off the main actor.
    public static func compute(forAppBundle appURL: URL, build: String? = nil, commit: String? = nil) throws -> UpdateComponentManifest {
        var isDir: ObjCBool = false
        guard FileManager.checked.fileExists(atPath: appURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw ManifestError.bundleNotFound(appURL.path)
        }
        let native = try hashNativeLayer(appRoot: appURL)
        let webviews = try hashWebviewsLayer(appRoot: appURL)
        let daemon = try hashAcpmuxLayer(appRoot: appURL)
        let resolvedBuild = build ?? readInfoPlistBuild(appRoot: appURL)
        return UpdateComponentManifest(
            schema: currentSchema,
            build: resolvedBuild,
            commit: commit,
            nativeAppSHA256: native,
            webviewsBundleSHA256: webviews,
            acpmuxBinSHA256: daemon
        )
    }

    static func isHex64(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
}

/// Runtime-layer classification for an incoming nightly release compared against the installed app.
nonisolated public enum NightlyUpdateKind: String, Sendable, Equatable, Codable {
    case unchanged
    case webviewsOnly = "webviews_only"
    case daemonOnly = "daemon_only"
    case webviewsAndDaemon = "webviews_and_daemon"
    case fullRestartRequired = "full_restart_required"

    public var requiresAppRestart: Bool { self == .fullRestartRequired }
    public var canHotSwapWebviews: Bool { self == .webviewsOnly || self == .webviewsAndDaemon }
}

/// Result of comparing an installed ``UpdateComponentManifest`` with an incoming nightly manifest.
nonisolated public struct UpdateComponentDiff: Sendable, Equatable {
    public let kind: NightlyUpdateKind
    public let nativeChanged: Bool
    public let webviewsChanged: Bool
    public let daemonChanged: Bool
    public let reason: String

    public var requiresAppRestart: Bool { kind.requiresAppRestart }
    public var canHotSwapWebviews: Bool { kind.canHotSwapWebviews }

    /// Classifies an update strictly fail-closed: unverified signatures, missing manifests,
    /// unsupported schemas, malformed digests, or any native-layer digest change always require a
    /// full restart.
    public static func classify(
        installed: UpdateComponentManifest?,
        incoming: UpdateComponentManifest?,
        signatureVerified: Bool = true
    ) -> UpdateComponentDiff {
        guard signatureVerified else {
            return UpdateComponentDiff(
                kind: .fullRestartRequired, nativeChanged: true, webviewsChanged: true, daemonChanged: true,
                reason: "incoming update signature not verified"
            )
        }
        guard let installed, let incoming else {
            return UpdateComponentDiff(
                kind: .fullRestartRequired, nativeChanged: true, webviewsChanged: true, daemonChanged: true,
                reason: "missing component manifest"
            )
        }
        guard installed.hasValidDigests, incoming.hasValidDigests else {
            return UpdateComponentDiff(
                kind: .fullRestartRequired, nativeChanged: true, webviewsChanged: true, daemonChanged: true,
                reason: "invalid component digest or schema"
            )
        }
        let nativeChanged = installed.nativeAppSHA256 != incoming.nativeAppSHA256
        let webviewsChanged = installed.webviewsBundleSHA256 != incoming.webviewsBundleSHA256
        let daemonChanged = installed.acpmuxBinSHA256 != incoming.acpmuxBinSHA256

        if nativeChanged {
            return UpdateComponentDiff(
                kind: .fullRestartRequired, nativeChanged: true, webviewsChanged: webviewsChanged, daemonChanged: daemonChanged,
                reason: "native app binary/framework digest changed"
            )
        }
        switch (webviewsChanged, daemonChanged) {
        case (true, true):
            return UpdateComponentDiff(
                kind: .webviewsAndDaemon, nativeChanged: false, webviewsChanged: true, daemonChanged: true,
                reason: "native app unchanged; webviews and acpmux daemon changed"
            )
        case (true, false):
            return UpdateComponentDiff(
                kind: .webviewsOnly, nativeChanged: false, webviewsChanged: true, daemonChanged: false,
                reason: "native app and acpmux daemon unchanged; only webviews changed"
            )
        case (false, true):
            return UpdateComponentDiff(
                kind: .daemonOnly, nativeChanged: false, webviewsChanged: false, daemonChanged: true,
                reason: "native app and webviews unchanged; only acpmux daemon changed"
            )
        case (false, false):
            return UpdateComponentDiff(
                kind: .unchanged, nativeChanged: false, webviewsChanged: false, daemonChanged: false,
                reason: "all runtime component digests match"
            )
        }
    }
}
