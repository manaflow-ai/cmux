public import Foundation

/// Reads a Files & Folders grant without prompting: TCC's `TCCAccessPreflight` answers for this
/// process (0 granted, 1 denied, 2 not decided yet, verified on macOS 27). The symbol lives in a
/// private framework, so it is found at run time; a macOS without it reads `unknown`, and the
/// row sends the person to System Settings.
///
/// ```swift
/// FolderAccessCheck().status(.desktopFolder) // .notDetermined until macOS asked once
/// FolderAccessCheck(preflight: { _ in 1 }).status(.downloadsFolder) // .denied
/// ```
public nonisolated struct FolderAccessCheck: Sendable {
    /// Answers TCC's raw preflight for one service, or nil when it cannot be asked.
    public typealias Preflight = @Sendable (String) -> Int32?

    private let preflight: Preflight

    /// - Parameter preflight: TCC's answer by service; tests pass their own.
    public init(preflight: @escaping Preflight = FolderAccessCheck.systemPreflight) {
        self.preflight = preflight
    }

    /// The grant now, never by prompting. A kind that is not a Files & Folders grant reads `unknown`.
    public func status(_ kind: PermissionKind) -> PermissionStatus {
        guard let service = kind.tccService, let raw = preflight(service) else { return .unknown }
        return Self.status(raw)
    }

    /// TCC's preflight answer as a ``PermissionStatus``.
    static func status(_ raw: Int32) -> PermissionStatus {
        switch raw {
        case 0: .granted
        case 1: .denied
        case 2: .notDetermined
        default: .unknown
        }
    }

    /// `TCCAccessPreflight(service, nil)` of this process; nil when the symbol is missing.
    public static let systemPreflight: Preflight = { service in
        guard let function = tccAccessPreflight else { return nil }
        return function(service as CFString, nil)
    }

    typealias PreflightFunction = @convention(c) (CFString, CFDictionary?) -> Int32

    /// TCC.framework's `TCCAccessPreflight`, resolved once (first read is off the main actor:
    /// ``SystemPermissionAccess/folderAccess(_:)``); nil when missing.
    static let tccAccessPreflight: PreflightFunction? = {
        // concurrency-allow: resolved once, first from SystemPermissionAccess.folderAccess, which runs off the main actor (@concurrent)
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY),
              let symbol = dlsym(handle, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(symbol, to: PreflightFunction.self)
    }()
}

extension SystemPermissionAccess {
    /// A Files & Folders grant of this process, read without prompting (``FolderAccessCheck``).
    @concurrent nonisolated public func folderAccess(_ kind: PermissionKind) async -> PermissionStatus {
        FolderAccessCheck().status(kind)
    }

    /// Opens the kind's folder for reading from this process, which is what makes macOS ask the
    /// person once (the call returns after they answer). False when there is nothing to open
    /// (no external drive or file server is mounted, iCloud Drive is off), so macOS cannot ask.
    @concurrent nonisolated public func askForFolder(_ kind: PermissionKind) async -> Bool {
        guard let url = Self.folder(for: kind) else { return false }
        _ = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        return true
    }

    /// The folder whose first read asks for `kind`: the user's Desktop, Documents or Downloads,
    /// iCloud Drive's folder, or the first mounted external drive or file server.
    nonisolated static func folder(for kind: PermissionKind) -> URL? {
        let files = FileManager.default
        switch kind {
        case .desktopFolder: return files.urls(for: .desktopDirectory, in: .userDomainMask).first
        case .documentsFolder: return files.urls(for: .documentDirectory, in: .userDomainMask).first
        case .downloadsFolder: return files.urls(for: .downloadsDirectory, in: .userDomainMask).first
        case .iCloudDrive:
            let drive = files.homeDirectoryForCurrentUser.appending(path: "Library/Mobile Documents/com~apple~CloudDocs")
            return files.fileExists(atPath: drive.path) ? drive : nil
        case .removableVolumes, .networkVolumes:
            let keys: [URLResourceKey] = [.volumeIsLocalKey, .volumeIsInternalKey, .volumeIsRootFileSystemKey]
            let volumes = files.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
            return volumes.first { volume in
                guard let values = try? volume.resourceValues(forKeys: Set(keys)), values.volumeIsRootFileSystem != true else { return false }
                let local = values.volumeIsLocal ?? true
                return kind == .networkVolumes ? !local : local && values.volumeIsInternal == false
            }
        case .fullDiskAccess, .accessibility, .screenRecording, .automation, .camera, .microphone, .computerUse, .bluetooth:
            return nil
        }
    }
}
