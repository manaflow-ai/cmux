public import CmuxNextPageContract
import Darwin
import Foundation

/// Which file `cmux-page://cmux.diff/__patch/<token>/<path>` names, by the rules
/// the classic `cmux-diff-viewer://` handler and the sidecar's manifest use
/// (Native/DiffSidecar/src/manifest.rs):
/// - the token is this tab's own (one tab never reads another's patches);
/// - `/<path>` is a request path the token's manifest lists, a local
///   `text/x-diff` `.patch` entry (no remote URL);
/// - the entry's file, with every symlink resolved, is a regular file inside
///   the resolved session root, compared by path components.
/// Blocking file IO: call it off the main actor.
nonisolated struct DiffPatchResolver: Sendable {
    let root: URL
    let token: String

    static let prefix = "__patch"
    static let mimeType = "text/x-diff"
    static let maximumManifestBytes = 4 * 1024 * 1024
    static let maximumFiles = 4096
    /// The sidecar's own patch limit (MAX_SESSION_PATCH_BYTES).
    static let maximumPatchBytes = 512 * 1024 * 1024

    /// The sidecar's `valid_token`: 16 to 80 ASCII letters, digits and dashes.
    static func isValidToken(_ token: String) -> Bool {
        DiffPathValidator().isValidToken(token)
    }

    /// The sidecar's `valid_request_path` for `/` + `components`.
    static func requestPath(_ components: [String]) -> String? {
        DiffPathValidator().requestPath(components)
    }

    /// The patch file of `request`, nil for anything the rules above refuse.
    func file(for request: PageResourceRequest) -> URL? {
        let validator = DiffPathValidator()
        guard request.prefix == Self.prefix, let first = request.path.first, first == token, validator.isValidToken(token),
              let path = validator.requestPath(Array(request.path.dropFirst())), path.hasSuffix(".patch"),
              let data = manifestData(),
              let entry = DiffPatchManifestScanner().findManifestEntry(
                  data: data, expectedToken: token, requestPath: path, maximumFiles: Self.maximumFiles
              ),
              entry.mimeType == Self.mimeType, entry.remote == false else { return nil }
        return contained(entry.filePath)
    }

    /// The local files the manifest lists inside the root (for cleanup).
    func listedFiles() -> [URL] {
        let scanner = DiffPatchManifestScanner()
        guard let data = manifestData(),
              let list = scanner.parseManifestEntries(data: data, expectedToken: token, maximumFiles: Self.maximumFiles),
              !list.isEmpty, let rootPath = Self.realPath(root.path) else { return [] }
        var out: [URL] = []
        out.reserveCapacity(list.count)
        for entry in list where !entry.remote {
            if let url = contained(entry.filePath, resolvedRoot: rootPath, scanner: scanner) {
                out.append(url)
            }
        }
        return out
    }

    private func manifestData() -> Data? {
        guard Self.isValidToken(token) else { return nil }
        let url = root.appending(path: ".manifest-\(token).json")
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= Int64(Self.maximumManifestBytes),
              // concurrency-allow: nonisolated resolver; DiffPatchSource calls it from a @concurrent read
              let data = try? Data(contentsOf: url) else { return nil }
        return data
    }

    /// `path` resolved, when it is a regular file strictly inside the resolved root.
    private func contained(_ path: String) -> URL? {
        guard let rootPath = Self.realPath(root.path) else { return nil }
        return contained(path, resolvedRoot: rootPath, scanner: DiffPatchManifestScanner())
    }

    private func contained(_ path: String, resolvedRoot rootPath: String, scanner: DiffPatchManifestScanner) -> URL? {
        guard !path.isEmpty, let filePath = Self.realPath(path),
              scanner.isStrictlyContained(filePath: filePath, insideRoot: rootPath) else { return nil }
        var info = stat()
        guard stat(filePath, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= Int64(Self.maximumPatchBytes) else { return nil }
        return URL(fileURLWithPath: filePath)
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// The diff page's `__patch/` prefix (diff-host.md decision c): serves one
/// tab's patches through ``DiffPatchResolver`` with that tab's current grant,
/// read off the main actor, with the sidecar's MIME type. Nothing is served
/// while the tab has no grant. The tab's page view keeps it alive.
public final class DiffPatchSource: PageDynamicResourceSource {
    private let current: () -> Task<DiffTabReady, any Error>?

    /// `current` is the tab's grant now (its provider's).
    public init(current: @escaping () -> Task<DiffTabReady, any Error>?) {
        self.current = current
    }

    convenience init(ready: Task<DiffTabReady, any Error>) {
        self.init { ready }
    }

    public func resource(for request: PageResourceRequest) async -> PageResource? {
        guard let grant = try? await current()?.value.grant else { return nil }
        return await Self.read(DiffPatchResolver(root: grant.root, token: grant.token), request)
    }

    @concurrent private static func read(_ resolver: DiffPatchResolver, _ request: PageResourceRequest) async -> PageResource? {
        // concurrency-allow: @concurrent, so this mapped read never runs on the main actor
        guard let file = resolver.file(for: request), let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        return PageResource(data: data, mimeType: DiffPatchResolver.mimeType + "; charset=utf-8")
    }
}
