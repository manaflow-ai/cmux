import CmuxNextCompat
import Darwin
public import Foundation
import os

/// Checked local directory listing, relative path containment, and user-facing error text for the
/// Files page (`FileTreePageProvider`), kept in the `CmuxNextFiles` domain package.
public nonisolated struct FileTreeLocalSupport {
    public nonisolated init() {}
    /// Inline reads stay below Chromium's 4 MiB page-bridge frame limit; larger files offer Open in Tab.
    public static let maximumInlineBytes = 2 * 1024 * 1024
    private static let maximumInspectedEntries = 4_000
    private static let maximumReturnedEntries = 500

    public struct DirectoryEntry: Sendable, Equatable {
        public let name: String
        public let isDirectory: Bool

        public init(name: String, isDirectory: Bool) {
            self.name = name
            self.isDirectory = isDirectory
        }
    }

    public struct DirectoryListing: Sendable, Equatable {
        public let entries: [DirectoryEntry]
        public let truncated: Bool

        public init(entries: [DirectoryEntry], truncated: Bool) {
            self.entries = entries
            self.truncated = truncated
        }
    }

    public enum PathError: Error, Sendable, Equatable {
        case missing
        case outsideRoot
    }

    public enum MkdirError: Error, Sendable, Equatable {
        case alreadyExists
        case failed
    }

    private static let maximumGitStatusEntries = 2_000
    private static let maximumGitOutputBytes = 2 * 1024 * 1024

    private struct ActiveProcess: Sendable {
        var pid: Int32?
        var cancelled = false
    }

    /// Resolves `path` ('/'-separated, "" for root) inside `folder`, running local symlink checks off main.
    public static func resolveOffMain(_ path: String?, in folder: URL, onMachine: Bool) async throws -> URL {
        if onMachine { return try resolve(path, in: folder, onMachine: true) }
        return try await Task.detached(priority: .userInitiated) {
            try resolve(path, in: folder, onMachine: false)
        }.value
    }

    /// `path` ('/'-separated, "" for the folder itself) inside `folder`; anything that could leave it
    /// (absolute, `..`, `.`, empty components, NUL, or a symlink pointing outside) is refused; `onMachine`, by spelling alone.
    public static func resolve(_ path: String?, in folder: URL, onMachine: Bool = false) throws -> URL {
        guard let path else { throw PathError.missing }
        guard !path.isEmpty else { return folder }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.contains("\u{0}"), parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw PathError.outsideRoot
        }
        if onMachine { return parts.reduce(folder) { $0.appendingPathComponent(String($1), isDirectory: false) } }
        let target = parts.reduce(folder) { $0.appendingPathComponent(String($1)) }
        let root = realPath(folder)
        let real = realPath(target)
        guard real == root || real.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
            throw PathError.outsideRoot
        }
        return target
    }

    private static func realPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while (try? FileManager.checked.attributesOfItem(atPath: existing.path)) == nil, existing.pathComponents.count > 1 {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return missing.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.path
    }

    /// Lists a local directory off the main actor using checked blocking seams, bounded and cancellable.
    public static func listLocalDirectory(_ directory: URL) async throws -> DirectoryListing {
        let task = Task.detached(priority: .userInitiated) {
            let keys: [URLResourceKey] = [.isDirectoryKey, .nameKey]
            let urls = try FileManager.checked.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants])
            let ignored: Set<String> = [".git", ".DS_Store"]
            var items: [DirectoryEntry] = []
            items.reserveCapacity(min(urls.count, Self.maximumReturnedEntries))
            var truncated = false
            for (index, url) in urls.enumerated() {
                if index & 63 == 0 { try Task.checkCancellation() }
                if items.count >= Self.maximumInspectedEntries {
                    truncated = true
                    break
                }
                let name = url.lastPathComponent
                if ignored.contains(name) { continue }
                let isDir = (try? url.blockingResourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                items.append(DirectoryEntry(name: name, isDirectory: isDir))
            }
            try Task.checkCancellation()
            items.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            if items.count > Self.maximumReturnedEntries { truncated = true }
            return DirectoryListing(entries: Array(items.prefix(Self.maximumReturnedEntries)), truncated: truncated)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Returns whether `url` exists on disk as a readable directory (and not an app/package bundle).
    public static func isDirectory(_ url: URL) async -> Bool {
        let task = Task.detached(priority: .userInitiated) { () -> Bool in
            if Task.isCancelled { return false }
            guard let values = try? url.blockingResourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
                  values.isDirectory == true, values.isPackage != true else {
                return false
            }
            return FileManager.checked.isReadableFile(atPath: url.path)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Creates a local directory off the main actor without creating missing intermediates.
    public static func createDirectory(_ directory: URL) async throws {
        let task = Task.detached(priority: .userInitiated) {
            do {
                try FileManager.checked.createDirectory(at: directory, withIntermediateDirectories: false, attributes: nil)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                throw MkdirError.alreadyExists
            } catch {
                throw MkdirError.failed
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Returns an inline `data:` URL for a local image file up to `maxBytes`, or `nil` for non-images or oversized files.
    public static func imageDataURL(for file: URL, maxBytes: Int = maximumInlineBytes) async -> String? {
        guard let mime = imageMimeType(for: file.pathExtension) else { return nil }
        let task = Task.detached(priority: .userInitiated) { () -> String? in
            if Task.isCancelled { return nil }
            guard let size = try? file.blockingResourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= maxBytes else {
                return nil
            }
            guard let data = try? Data(blockingContentsOf: file), data.count <= maxBytes else { return nil }
            return "data:\(mime);base64,\(data.base64EncodedString())"
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func imageMimeType(for ext: String) -> String? {
        switch ext.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "svg": "image/svg+xml"
        case "ico": "image/x-icon"
        case "bmp": "image/bmp"
        case "avif": "image/avif"
        default: nil
        }
    }

    /// Reads local git working-tree status badges relative to `folder` (`M`, `U`, `A`, `D`, `R`), returning `{}` outside a git repo.
    public static func gitStatus(in folder: URL) async -> [String: String] {
        let active = OSAllocatedUnfairLock(initialState: ActiveProcess())
        let task = Task.detached(priority: .utility) { () -> [String: String] in
            if Task.isCancelled { return [:] }
            // The folder's repository may be anyone's: it runs no program of its own here (`UntrustedGitRead`).
            guard let plain = UntrustedGitRead.environment(ProcessInfo.processInfo.environment),
                  let prefixData = runGit(UntrustedGitRead.arguments(["rev-parse", "--show-prefix"], in: folder.path), plain, active: active) else { return [:] }
            if Task.isCancelled { return [:] }
            let rawPrefix = String(decoding: prefixData, as: UTF8.self).trimmingCharacters(in: .newlines)
            let prefix = rawPrefix.isEmpty ? "" : (rawPrefix.hasSuffix("/") ? rawPrefix : rawPrefix + "/")
            // `config` exits 1 when the settings name no filter; a listing cut at the bound could lack one.
            guard let filters = runGit(UntrustedGitRead.filterListing(in: folder.path), plain, orStatus: 1, active: active),
                  filters.count < maximumGitOutputBytes,
                  let blanked = UntrustedGitRead.environment(plain, blanking: String(decoding: filters, as: UTF8.self)),
                  let statusData = runGit(UntrustedGitRead.arguments(["status", "--porcelain=v1", "-z", "--untracked-files=normal"], in: folder.path),
                                          blanked, active: active) else { return [:] }
            return parseGitStatusZ(statusData, strippingPrefix: prefix)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
            let pid = active.withLock { state -> Int32? in
                state.cancelled = true
                let running = state.pid
                state.pid = nil
                return running
            }
            if let pid, pid > 0 { _ = kill(pid, SIGTERM) }
        }
    }

    /// git's output when it exits with 0 or `other`.
    private static func runGit(_ arguments: [String], _ environment: [String: String], orStatus other: Int32 = 0,
                               active: OSAllocatedUnfairLock<ActiveProcess>) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let shouldStart = active.withLock { !$0.cancelled }
        guard shouldStart else { return nil }
        do {
            try process.blockingRun()
        } catch {
            return nil
        }
        let pid = process.processIdentifier
        let cancelledDuringLaunch = active.withLock { state -> Bool in
            if state.cancelled { return true }
            state.pid = pid
            return false
        }
        if cancelledDuringLaunch {
            process.terminate()
            process.blockingWaitUntilExit()
            return nil
        }
        var data = Data()
        while data.count < maximumGitOutputBytes {
            guard let chunk = try? out.fileHandleForReading.blockingRead(upToCount: min(65_536, maximumGitOutputBytes - data.count)),
                  !chunk.isEmpty else { break }
            data.append(chunk)
        }
        let hitCap = data.count >= maximumGitOutputBytes
        active.withLock { state in
            if state.pid == pid { state.pid = nil }
        }
        if hitCap, process.isRunning {
            try? out.fileHandleForReading.close()
            process.terminate()
        }
        process.blockingWaitUntilExit()
        if process.terminationStatus == 0 || process.terminationStatus == other { return data }
        if hitCap, let lastNul = data.lastIndex(of: 0) { return data[...lastNul] }
        return nil
    }

    static func parseGitStatusZ(_ data: Data, strippingPrefix prefix: String) -> [String: String] {
        guard !data.isEmpty else { return [:] }
        let scanner = FilePathFastScanner()
        let prefixUTF8 = Array(prefix.utf8)
        let prefixIsASCII = prefixUTF8.withUnsafeBufferPointer { scanner.isASCII($0) }
        var statuses: [String: String] = [:]
        data.withUnsafeBytes { raw in
            guard let rawBase = raw.baseAddress else { return }
            let base = rawBase.assumingMemoryBound(to: UInt8.self)
            let total = raw.count
            var cursor = 0
            while cursor < total && statuses.count < maximumGitStatusEntries {
                let remaining = total &- cursor
                let tokenEnd: Int
                if let nulPtr = memchr(base.advanced(by: cursor), 0, remaining) {
                    tokenEnd = base.distance(to: nulPtr.assumingMemoryBound(to: UInt8.self))
                } else {
                    tokenEnd = total
                }
                let tokenLen = tokenEnd &- cursor
                let tokenStart = cursor
                cursor = tokenEnd < total ? (tokenEnd &+ 1) : total
                guard tokenLen >= 4 else { continue }
                let x = base[tokenStart]
                let y = base[tokenStart &+ 1]
                guard base[tokenStart &+ 2] == 0x20 else { continue }
                let isRenameOrCopy = x == 0x52 || x == 0x43 || y == 0x52 || y == 0x43 // 'R' or 'C'
                if isRenameOrCopy && cursor < total {
                    let skipRem = total &- cursor
                    if let nextNul = memchr(base.advanced(by: cursor), 0, skipRem) {
                        cursor = base.distance(to: nextNul.assumingMemoryBound(to: UInt8.self)) &+ 1
                    } else {
                        cursor = total
                    }
                }
                if x == 0x21 && y == 0x21 { continue } // '!!' ignored
                var pathStart = tokenStart &+ 3
                var pathEnd = tokenEnd
                let relative: String
                if prefixUTF8.isEmpty {
                    while pathEnd > pathStart && base[pathEnd &- 1] == 0x2F { pathEnd &-= 1 }
                    guard pathEnd > pathStart else { continue }
                    relative = String(decoding: UnsafeBufferPointer(start: base.advanced(by: pathStart), count: pathEnd &- pathStart), as: UTF8.self)
                } else if prefixIsASCII {
                    let pathLen = pathEnd &- pathStart
                    let pLen = prefixUTF8.count
                    let prefixMatchesBytes = pathLen >= pLen && prefixUTF8.withUnsafeBufferPointer { pBuf in
                        guard let pBase = pBuf.baseAddress else { return false }
                        return memcmp(base.advanced(by: pathStart), pBase, pLen) == 0
                    }
                    let boundarySafe = pathLen == pLen || (pathLen > pLen && base[pathStart &+ pLen] < 0x80)
                    if prefixMatchesBytes && boundarySafe {
                        pathStart &+= pLen
                        while pathEnd > pathStart && base[pathEnd &- 1] == 0x2F { pathEnd &-= 1 }
                        guard pathEnd > pathStart else { continue }
                        relative = String(decoding: UnsafeBufferPointer(start: base.advanced(by: pathStart), count: pathEnd &- pathStart), as: UTF8.self)
                    } else if boundarySafe && scanner.isASCII(UnsafeBufferPointer(start: base.advanced(by: pathStart), count: min(pathLen, pLen))) {
                        continue
                    } else {
                        let rawPath = String(decoding: UnsafeBufferPointer(start: base.advanced(by: pathStart), count: pathLen), as: UTF8.self)
                        guard rawPath.hasPrefix(prefix) else { continue }
                        var trimmed = String(rawPath.dropFirst(prefix.count))
                        while trimmed.hasSuffix("/") { trimmed.removeLast() }
                        guard !trimmed.isEmpty else { continue }
                        relative = trimmed
                    }
                } else {
                    let rawPath = String(decoding: UnsafeBufferPointer(start: base.advanced(by: pathStart), count: pathEnd &- pathStart), as: UTF8.self)
                    guard rawPath.hasPrefix(prefix) else { continue }
                    var trimmed = String(rawPath.dropFirst(prefix.count))
                    while trimmed.hasSuffix("/") { trimmed.removeLast() }
                    guard !trimmed.isEmpty else { continue }
                    relative = trimmed
                }
                let badge: String
                if x == 0x3F && y == 0x3F { badge = "U" } // '??'
                else if x == 0x52 || y == 0x52 { badge = "R" } // 'R'
                else if x == 0x44 || y == 0x44 { badge = "D" } // 'D'
                else if x == 0x41 || y == 0x41 { badge = "A" } // 'A'
                else { badge = "M" }
                statuses[relative] = badge
            }
        }
        return statuses
    }

    public static func userMessage(for error: any Error, fallback: String) -> String {
        if let mkdirError = error as? MkdirError {
            switch mkdirError {
            case .alreadyExists: return "A folder with that name already exists."
            case .failed: return fallback
            }
        }
        if let openError = error as? FileOpenFailure {
            switch openError {
            case .notFound: return "The file no longer exists."
            case .notFile: return "Cannot open a folder as a file."
            case .tooLarge: return "The file is too large to open inline."
            case .unavailable: return fallback
            }
        }
        if let saveError = error as? FileSaveFailure {
            switch saveError {
            case .readOnly: return "This file is read-only."
            case .conflict: return "The file changed on disk. Reopen to see the latest version."
            case .deleted: return "The file was removed from disk."
            case .failed: return fallback
            }
        }
        return fallback
    }
}
