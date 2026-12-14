import CmuxNextCompat
import CryptoKit
import Foundation

/// Canonical SHA-256 layer hashing for ``UpdateComponentManifest`` (mirrors
/// `scripts/cmux-next/component-hash-manifest.py` byte-for-byte).
nonisolated extension UpdateComponentManifest {
    static let webviewsRoots: [String] = [
        "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages",
        "Contents/Resources/CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane",
        "Contents/Resources/CmuxNext_CmuxNextAgentActivity.bundle/Contents/Resources/agent-activity",
        "Contents/Resources/markdown-viewer/webviews-app",
    ]

    static let webviewsBundleSubtrees: [String] = Array(webviewsRoots.prefix(3))

    static let nativeTopDirs: [String] = [
        "Contents/MacOS",
        "Contents/Frameworks",
        "Contents/Helpers",
        "Contents/PlugIns",
    ]

    static let acpmuxExcludedBinNames: Set<String> = [
        "acpmux", "cmux", "cmux-tui", "cmux-cloud-v2-bridge", "daemon-capabilities.json",
    ]

    static let skippedComponentNames: Set<String> = [
        ".DS_Store", "_CodeSignature", "CodeResources",
    ]

    enum HashEntryKind { case file, symlink }
    struct HashEntry {
        let kind: HashEntryKind
        let relPath: String
        let url: URL
    }

    static func utf8Sort(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    static func updateRegularFile(_ hasher: inout SHA256, relPath: String, url: URL) throws {
        let attrs = try FileManager.checked.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        hasher.update(data: Data("F\0\(relPath)\0\(size)\0".utf8))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
    }

    static func updateSymlink(_ hasher: inout SHA256, relPath: String, target: String) {
        hasher.update(data: Data("L\0\(relPath)\0\(target)\0".utf8))
    }

    static func updateMarker(_ hasher: inout SHA256, kind: String, relPath: String) {
        hasher.update(data: Data("\(kind)\0\(relPath)\0".utf8))
    }

    static func hexDigest(_ hasher: SHA256) -> String {
        hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fileType(at url: URL) -> FileAttributeType? {
        (try? FileManager.checked.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    static func isWithinRoot(_ rootResolved: String, candidate: URL) -> Bool {
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath().path
        return resolved == rootResolved || resolved.hasPrefix(rootResolved + "/")
    }

    static func collectTreeEntries(
        appRoot: URL,
        relDir: String,
        allowSymlinks: Bool,
        excludedPrefixes: [String] = []
    ) throws -> [HashEntry] {
        var entries: [HashEntry] = []
        func walk(_ current: URL, _ currentRel: String) throws {
            let names = try FileManager.checked.contentsOfDirectory(atPath: current.path).sorted(by: utf8Sort)
            for name in names {
                if skippedComponentNames.contains(name) { continue }
                let childRel = "\(currentRel)/\(name)"
                if excludedPrefixes.contains(where: { childRel == $0 || childRel.hasPrefix($0 + "/") }) { continue }
                let child = current.appending(path: name, directoryHint: .notDirectory)
                guard let kind = fileType(at: child) else { continue }
                if kind == .typeSymbolicLink {
                    guard allowSymlinks else { throw ManifestError.symlinkNotAllowed(childRel) }
                    entries.append(HashEntry(kind: .symlink, relPath: childRel, url: child))
                } else if kind == .typeDirectory {
                    try walk(current.appending(path: name, directoryHint: .isDirectory), childRel)
                } else if kind == .typeRegular {
                    entries.append(HashEntry(kind: .file, relPath: childRel, url: child))
                } else {
                    throw ManifestError.unexpectedFileType(childRel)
                }
            }
        }
        try walk(appRoot.appending(path: relDir, directoryHint: .isDirectory), relDir)
        entries.sort { utf8Sort($0.relPath, $1.relPath) }
        return entries
    }

    static func hashWebviewsLayer(appRoot: URL) throws -> String {
        var hasher = SHA256()
        for relRoot in webviewsRoots {
            let rootURL = appRoot.appending(path: relRoot, directoryHint: .isDirectory)
            guard let kind = fileType(at: rootURL) else {
                updateMarker(&hasher, kind: "M", relPath: relRoot)
                continue
            }
            if kind == .typeSymbolicLink { throw ManifestError.symlinkNotAllowed(relRoot) }
            guard kind == .typeDirectory else { throw ManifestError.unexpectedFileType(relRoot) }
            let entries = try collectTreeEntries(appRoot: appRoot, relDir: relRoot, allowSymlinks: false)
            if entries.isEmpty {
                updateMarker(&hasher, kind: "E", relPath: relRoot)
                continue
            }
            for entry in entries {
                try updateRegularFile(&hasher, relPath: entry.relPath, url: entry.url)
            }
        }
        return hexDigest(hasher)
    }

    static func hashAcpmuxLayer(appRoot: URL) throws -> String {
        var hasher = SHA256()
        let rootResolved = appRoot.standardizedFileURL.resolvingSymlinksInPath().path
        let binDir = appRoot.appending(path: "Contents/Resources/bin", directoryHint: .isDirectory)

        let primary: URL? = ["acpmux", "cmux"]
            .map { binDir.appending(path: $0, directoryHint: .notDirectory) }
            .first { fileType(at: $0) != nil }
        if let primary {
            guard isWithinRoot(rootResolved, candidate: primary) else {
                throw ManifestError.symlinkEscape("Contents/Resources/bin/acpmux")
            }
            let resolved = primary.standardizedFileURL.resolvingSymlinksInPath()
            guard fileType(at: resolved) == .typeRegular else {
                throw ManifestError.unexpectedFileType("Contents/Resources/bin/acpmux")
            }
            try updateRegularFile(&hasher, relPath: "Contents/Resources/bin/acpmux", url: resolved)
        } else {
            updateMarker(&hasher, kind: "M", relPath: "Contents/Resources/bin/acpmux")
        }

        let capsRel = "Contents/Resources/bin/daemon-capabilities.json"
        let capsURL = appRoot.appending(path: capsRel, directoryHint: .notDirectory)
        if let kind = fileType(at: capsURL) {
            if kind == .typeSymbolicLink { throw ManifestError.symlinkNotAllowed(capsRel) }
            guard kind == .typeRegular else { throw ManifestError.unexpectedFileType(capsRel) }
            try updateRegularFile(&hasher, relPath: capsRel, url: capsURL)
        } else {
            updateMarker(&hasher, kind: "M", relPath: capsRel)
        }

        let bridgeRel = "Contents/Resources/bin/cmux-cloud-v2-bridge"
        let bridgeURL = appRoot.appending(path: bridgeRel, directoryHint: .notDirectory)
        if let kind = fileType(at: bridgeURL) {
            if kind == .typeSymbolicLink {
                guard isWithinRoot(rootResolved, candidate: bridgeURL) else {
                    throw ManifestError.symlinkEscape(bridgeRel)
                }
                let target = try FileManager.checked.destinationOfSymbolicLink(atPath: bridgeURL.path)
                updateSymlink(&hasher, relPath: bridgeRel, target: target)
            } else if kind == .typeRegular {
                try updateRegularFile(&hasher, relPath: bridgeRel, url: bridgeURL)
            } else {
                throw ManifestError.unexpectedFileType(bridgeRel)
            }
        } else {
            updateMarker(&hasher, kind: "M", relPath: bridgeRel)
        }
        return hexDigest(hasher)
    }

    static func isAcpmuxBinEntry(name: String, url: URL, kind: FileAttributeType) -> Bool {
        if acpmuxExcludedBinNames.contains(name) { return true }
        if name.hasSuffix(".version") || name.hasSuffix(".version.json") { return true }
        if kind == .typeSymbolicLink,
           let target = try? FileManager.checked.destinationOfSymbolicLink(atPath: url.path),
           target == "cmux" || target == "./cmux" {
            return true
        }
        return false
    }

    static func hashNativeLayer(appRoot: URL) throws -> String {
        var hasher = SHA256()
        for relDir in nativeTopDirs {
            let dirURL = appRoot.appending(path: relDir, directoryHint: .isDirectory)
            guard let kind = fileType(at: dirURL) else {
                updateMarker(&hasher, kind: "M", relPath: relDir)
                continue
            }
            if kind == .typeSymbolicLink {
                let target = try FileManager.checked.destinationOfSymbolicLink(atPath: dirURL.path)
                updateSymlink(&hasher, relPath: relDir, target: target)
                continue
            }
            guard kind == .typeDirectory else { throw ManifestError.unexpectedFileType(relDir) }
            let entries = try collectTreeEntries(appRoot: appRoot, relDir: relDir, allowSymlinks: true)
            if entries.isEmpty {
                updateMarker(&hasher, kind: "E", relPath: relDir)
                continue
            }
            try feedEntries(&hasher, entries)
        }

        let assetsRel = "Contents/Resources/Assets.car"
        let assetsURL = appRoot.appending(path: assetsRel, directoryHint: .notDirectory)
        if fileType(at: assetsURL) == .typeRegular {
            try updateRegularFile(&hasher, relPath: assetsRel, url: assetsURL)
        } else {
            updateMarker(&hasher, kind: "M", relPath: assetsRel)
        }

        let binRel = "Contents/Resources/bin"
        let binURL = appRoot.appending(path: binRel, directoryHint: .isDirectory)
        if fileType(at: binURL) != .typeDirectory {
            updateMarker(&hasher, kind: "M", relPath: binRel)
        } else {
            var binEntries: [HashEntry] = []
            let names = try FileManager.checked.contentsOfDirectory(atPath: binURL.path).sorted(by: utf8Sort)
            for name in names {
                if skippedComponentNames.contains(name) { continue }
                let child = binURL.appending(path: name, directoryHint: .notDirectory)
                guard let kind = fileType(at: child), !isAcpmuxBinEntry(name: name, url: child, kind: kind) else { continue }
                let childRel = "\(binRel)/\(name)"
                if kind == .typeSymbolicLink {
                    binEntries.append(HashEntry(kind: .symlink, relPath: childRel, url: child))
                } else if kind == .typeRegular {
                    binEntries.append(HashEntry(kind: .file, relPath: childRel, url: child))
                } else if kind == .typeDirectory {
                    binEntries.append(contentsOf: try collectTreeEntries(appRoot: appRoot, relDir: childRel, allowSymlinks: true))
                }
            }
            binEntries.sort { utf8Sort($0.relPath, $1.relPath) }
            if binEntries.isEmpty {
                updateMarker(&hasher, kind: "E", relPath: binRel)
            } else {
                try feedEntries(&hasher, binEntries)
            }
        }

        let resURL = appRoot.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        var bundleEntries: [HashEntry] = []
        if fileType(at: resURL) == .typeDirectory {
            let names = try FileManager.checked.contentsOfDirectory(atPath: resURL.path).sorted(by: utf8Sort)
            for name in names where name.hasSuffix(".bundle") {
                let child = resURL.appending(path: name, directoryHint: .isDirectory)
                guard fileType(at: child) == .typeDirectory else { continue }
                bundleEntries.append(contentsOf: try collectTreeEntries(
                    appRoot: appRoot,
                    relDir: "Contents/Resources/\(name)",
                    allowSymlinks: true,
                    excludedPrefixes: webviewsBundleSubtrees
                ))
            }
        }
        bundleEntries.sort { utf8Sort($0.relPath, $1.relPath) }
        if bundleEntries.isEmpty {
            updateMarker(&hasher, kind: "E", relPath: "Contents/Resources/*.bundle")
        } else {
            try feedEntries(&hasher, bundleEntries)
        }
        return hexDigest(hasher)
    }

    static func feedEntries(_ hasher: inout SHA256, _ entries: [HashEntry]) throws {
        for entry in entries {
            switch entry.kind {
            case .file:
                try updateRegularFile(&hasher, relPath: entry.relPath, url: entry.url)
            case .symlink:
                let target = try FileManager.checked.destinationOfSymbolicLink(atPath: entry.url.path)
                updateSymlink(&hasher, relPath: entry.relPath, target: target)
            }
        }
    }

    static func readInfoPlistBuild(appRoot: URL) -> String? {
        let plistURL = appRoot.appending(path: "Contents/Info.plist", directoryHint: .notDirectory)
        guard let data = try? Data(blockingContentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let build = dict["CFBundleVersion"]
        else { return nil }
        return String(describing: build)
    }
}
