public import Foundation

/// Where this app's cmux engine lives: the bundle `scripts/cmux-next/bundle-engine.sh` copies into
/// `Contents/Resources/engine/` (the pinned `node`, the server's `server/bin.mjs`, the web client's
/// `web/index.html`), and the folder the engine keeps its state in.
///
/// ```swift
/// let location = try EngineLocation.resolve(bundleResources: Bundle.main.resourceURL,
///                                            environment: ProcessInfo.processInfo.environment,
///                                            allowsOverride: isDebugBuild)
/// ```
public nonisolated struct EngineLocation: Sendable, Equatable {
    /// The engine bundle's root (`Contents/Resources/engine`, or the dev override).
    public var root: URL

    /// The pinned Node binary that runs the server.
    public var node: URL { root.appendingPathComponent("node", isDirectory: false) }
    /// The server's entry script.
    public var serverEntry: URL { root.appendingPathComponent("server/bin.mjs", isDirectory: false) }
    /// The folder of the built web client the agent pane loads.
    public var webRoot: URL { root.appendingPathComponent("web", isDirectory: true) }
    /// The web client's page.
    public var webIndex: URL { webRoot.appendingPathComponent("index.html", isDirectory: false) }

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    /// The bundle's folder name under the app's resources.
    public static let resourceFolder = "engine"
    /// Names another engine bundle for a dev build (`engine/scripts/build-bundle.sh` output).
    /// Only read when the caller allows it (Debug builds).
    public static let bundleOverrideVariable = "CMUX_ENGINE_BUNDLE_DIR"

    /// The engine bundle of this app.
    ///
    /// - Parameters:
    ///   - bundleResources: The app's `Contents/Resources`, nil when unknown.
    ///   - environment: The process environment; ``bundleOverrideVariable`` names a dev bundle.
    ///   - allowsOverride: False in Release builds, so only the bundled engine runs there.
    ///   - fileExists: Checks a path (a test passes its own).
    /// - Throws: ``EngineUnavailable`` when the bundle or one of its parts is missing.
    public static func resolve(bundleResources: URL?, environment: [String: String], allowsOverride: Bool,
                               fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) })
        throws(EngineUnavailable) -> EngineLocation {
        let root: URL
        if allowsOverride, let override = environment[bundleOverrideVariable], !override.isEmpty {
            root = URL(fileURLWithPath: override, isDirectory: true)
        } else if let bundleResources {
            root = bundleResources.appendingPathComponent(resourceFolder, isDirectory: true)
        } else {
            throw EngineUnavailable(reason: .missingBundle, path: nil)
        }
        let location = EngineLocation(root: root)
        guard fileExists(location.root.path) else { throw EngineUnavailable(reason: .missingBundle, path: location.root.path) }
        for part in [location.node, location.serverEntry, location.webIndex] where !fileExists(part.path) {
            throw EngineUnavailable(reason: .incompleteBundle, path: part.path)
        }
        return location
    }

    /// The folder the engine keeps its state in (threads, the network access setting and port,
    /// paired devices), one per build, the same rule as the Chief home (`ChiefHome.resolve`):
    /// - a tagged dev build: `~/Library/Application Support/cmux/engine/<tag>`;
    /// - NIGHTLY, or a process without a bundle id: `.../engine` itself (where every build kept it before);
    /// - every other build (stable, RC, cmux NEXT): `.../engine/<bundle id>`.
    /// So two builds that run at the same time never share a state folder.
    ///
    /// - Parameters:
    ///   - tag: The dev build's tag, nil for a build without one.
    ///   - bundleID: This app's bundle id.
    ///   - applicationSupport: `~/Library/Application Support` (a test passes its own).
    public static func stateDirectory(tag: String?, bundleID: String? = Bundle.main.bundleIdentifier,
                                      applicationSupport: URL? = nil) -> URL {
        let support = applicationSupport
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let base = support.appendingPathComponent("cmux", isDirectory: true).appendingPathComponent(resourceFolder, isDirectory: true)
        if let tag = safeTag(tag) { return base.appendingPathComponent(tag, isDirectory: true) }
        guard let build = safeTag(bundleID), build != nightlyBundleID else { return base }
        return base.appendingPathComponent(build, isDirectory: true)
    }

    /// The one build that keeps the shared `.../engine` folder (`ChiefHome.nightlyBundleID`).
    static let nightlyBundleID = "com.cmuxterm.app.nightly"

    /// `tag` as one path component: letters, digits, `-`, `_` and `.`, never `.` or `..`.
    static func safeTag(_ tag: String?) -> String? {
        guard let tag, !tag.isEmpty, tag != ".", tag != ".." else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = String(String.UnicodeScalarView(tag.unicodeScalars.map { allowed.contains($0) ? $0 : "-" }))
        return cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ".")).isEmpty ? nil : cleaned
    }
}

/// Why this build cannot run the cmux engine. The agent pane says it in the person's words; the
/// path goes to the log only.
public nonisolated struct EngineUnavailable: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Reason: String, Sendable {
        /// No engine bundle in the app (a dev build made without one).
        case missingBundle
        /// The bundle lacks `node`, `server/bin.mjs` or `web/index.html`.
        case incompleteBundle
    }

    public var reason: Reason
    /// The path that was missing, for the log.
    public var path: String?

    public init(reason: Reason, path: String?) {
        self.reason = reason
        self.path = path
    }

    public var description: String { "engine unavailable: \(reason.rawValue) \(path ?? "-")" }
}
