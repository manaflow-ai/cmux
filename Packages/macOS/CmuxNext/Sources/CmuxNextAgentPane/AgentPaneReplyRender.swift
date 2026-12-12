import Darwin
import Foundation

/// A local HTML file a `render({ path })` tool call names (`render.load {path}`).
/// Read safely off the main actor: regular file only (no folder, FIFO, device or link),
/// `.html` or `.htm` extension, at most ``maximumBytes`` (1 MiB, matching `render_tool.rs`),
/// valid UTF-8, inside the chat's allowed local read roots and never on the deny list.
nonisolated struct AgentPaneReplyRender {
    static let maximumBytes = 1 << 20
    static let allowedExtensions: Set<String> = ["html", "htm"]

    static func isHTMLPath(_ path: String) -> Bool {
        allowedExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    @concurrent static func read(_ path: String, accept: @Sendable (String) -> Bool) async -> Result<String, AgentPaneReplyError> {
        var before = stat()
        guard lstat(path, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { return .failure(.pathInvalid) }
        guard before.st_size > 0, before.st_size <= maximumBytes else { return .failure(.pathInvalid) }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .failure(.pathInvalid) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_dev == before.st_dev, info.st_ino == before.st_ino,
              info.st_size > 0, info.st_size <= maximumBytes
        else { return .failure(.pathInvalid) }
        var real = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &real) != -1 else { return .failure(.pathInvalid) }
        let realPath = String(decoding: real.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard isHTMLPath(realPath), accept(realPath) else { return .failure(.pathInvalid) }
        let data: Data
        do {
            // concurrency-allow: read(_:) is @concurrent, so this read never runs on the main actor
            data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        } catch {
            return .failure(.pathInvalid)
        }
        guard !data.isEmpty, data.count <= maximumBytes,
              let html = String(data: data, encoding: .utf8),
              !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .failure(.pathInvalid) }
        return .success(html)
    }

    /// `render.load {path}`: loads a local self-contained HTML page for a file-backed `render` card
    /// without passing the HTML through model tokens.
    @MainActor static func load(
        _ text: String,
        paths: AgentPaneReplyPaths,
        isElsewhere: @MainActor () -> Bool
    ) async -> [String: Any] {
        guard !isElsewhere() else { return AgentPaneModel.replyFailure(.pathOutsideRoots) }
        guard let resolved = paths.resolveRenderHTML(text) else { return AgentPaneModel.replyFailure(.pathInvalid) }
        switch resolved.place {
        case .denied: return AgentPaneModel.replyFailure(.pathDenied)
        case .missing: return AgentPaneModel.replyFailure(.pathInvalid)
        case .outside: return AgentPaneModel.replyFailure(.pathOutsideRoots)
        case .root: break
        }
        guard !resolved.isFolder, isHTMLPath(resolved.path) else {
            return AgentPaneModel.replyFailure(.pathInvalid)
        }
        guard let canonical = AcpmuxPathPolicy.canonical(resolved.path) else { return AgentPaneModel.replyFailure(.pathInvalid) }
        guard !paths.isDenied(canonical), isHTMLPath(canonical) else {
            return AgentPaneModel.replyFailure(.pathDenied)
        }
        let accept: @Sendable (String) -> Bool = { real in
            !paths.isDenied(real) && paths.resolveRenderHTML(real)?.place == .root
        }
        let result = await read(canonical, accept: accept)
        guard !isElsewhere() else { return AgentPaneModel.replyFailure(.pathOutsideRoots) }
        switch result {
        case .success(let html):
            return AgentPaneReply.success(["html": html])
        case .failure(let error):
            return AgentPaneModel.replyFailure(error)
        }
    }
}
