public import CmuxNextFiles
public import Foundation

/// Serves local images referenced by a Markdown page (`__asset/<token>/<relative>` or
/// `__asset/<token>/?path=<absolute>`), bounded to the open document's folder or user-chosen
/// workspace roots after symlink resolution.
public nonisolated struct MarkdownLocalImageLoader {
    public nonisolated init() {}
    public static let imageTypes: [String: String] = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
        "svg": "image/svg+xml", "avif": "image/avif", "ico": "image/x-icon", "bmp": "image/bmp",
    ]
    public static let sizeLimit = 50 * 1024 * 1024

    @concurrent public static func load(request: PageResourceRequest, folder: URL, roots: FileWorkspaceRoots?) async -> PageResource? {
        if request.path.count == 1,
           let rawPath = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?
               .queryItems?.first(where: { $0.name == "path" })?.value {
            return await loadAbsolute(path: rawPath, folder: folder, roots: roots)
        }
        guard request.path.count >= 2 else { return nil }
        return await loadRelative(folder: folder, relative: request.path.dropFirst().joined(separator: "/"))
    }

    @concurrent public static func loadRelative(folder: URL, relative: String) async -> PageResource? {
        let real = folder.appending(path: relative).standardizedFileURL.resolvingSymlinksInPath()
        let base = folder.resolvingSymlinksInPath().path
        let prefix = base == "/" ? "/" : base + "/"
        guard real.path.hasPrefix(prefix) else { return nil }
        return read(at: real)
    }

    @concurrent public static func loadAbsolute(path: String, folder: URL, roots: FileWorkspaceRoots?) async -> PageResource? {
        guard path.hasPrefix("/"), !path.contains("\u{0}"), !path.split(separator: "/").contains("..") else { return nil }
        let real = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let base = folder.resolvingSymlinksInPath().path
        let prefix = base == "/" ? "/" : base + "/"
        guard real.path.hasPrefix(prefix) || roots?.contains(real.path) == true else { return nil }
        return read(at: real)
    }

    private static func read(at real: URL) -> PageResource? {
        guard let type = imageTypes[real.pathExtension.lowercased()],
              let values = try? real.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) <= sizeLimit,
              // concurrency-allow: called only from @concurrent helpers, off the main actor
              let data = try? Data(contentsOf: real) else { return nil }
        return PageResource(data: data, mimeType: type)
    }
}
