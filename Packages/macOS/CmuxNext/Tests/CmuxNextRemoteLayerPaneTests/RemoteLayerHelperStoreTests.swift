#if DEBUG
@testable import CmuxNextRemoteLayerPane
import Foundation
import Testing

@Suite(.serialized)
nonisolated struct RemoteLayerHelperStoreTests {
    private static let team = "ABCDE12345"

    private static func package() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "helper-store-\(UUID().uuidString)", directoryHint: .isDirectory)
        let app = folder.appending(path: "Palette.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: app.appending(path: "Contents/MacOS", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try Data("helper".utf8).write(to: app.appending(path: "Contents/MacOS/palette"))
        try Data("plist".utf8).write(to: app.appending(path: "Contents/Info.plist"))
        return app
    }

    private static func manifest(for app: URL) throws -> RemoteLayerHelperStore.Manifest {
        RemoteLayerHelperStore.Manifest(id: "com.example.palette", name: "Palette", developerTeamID: team,
                                        version: "1.2.0", downloadURL: URL(string: "https://example.invalid/palette.app")!,
                                        sha256: try RemoteLayerHelperStore.sha256(of: app), notarized: true)
    }

    private static func store(root: URL, manifest: RemoteLayerHelperStore.Manifest, current: String = "2.0.0",
                              inspection: RemoteLayerHelperStore.SignatureInspection? = nil) -> RemoteLayerHelperStore {
        let metadata = inspection ?? .init(teamID: manifest.developerTeamID, access: "see", background: true,
                                           storeID: manifest.id, version: manifest.version, minimumCmuxVersion: "1.0.0")
        return RemoteLayerHelperStore(root: root, currentCmuxVersion: current,
                                      operations: .init(inspect: { _ in metadata }))
    }

    @Test func manifestUsesThePublishedJSONShapeAndValidates() throws {
        let json = Data(#"{"id":"com.example.palette","name":"Palette","developer_team_id":"ABCDE12345","version":"1.2.0","download_url":"https://example.invalid/palette.app","sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","notarized":true}"#.utf8)
        let manifest = try RemoteLayerHelperStore.Manifest.decode(json)
        #expect(manifest.developerTeamID == Self.team)
        #expect(manifest.downloadURL.absoluteString == "https://example.invalid/palette.app")
        #expect(throws: RemoteLayerHelperStore.Failure.invalidManifest("download_url")) {
            try manifest.withDownloadURL(URL(string: "http://example.invalid/palette.app")!).validated()
        }
    }

    @Test func installCopiesAVerifiedPackageAndCanVerifyTheManagedCopy() throws {
        let app = try Self.package()
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let root = app.deletingLastPathComponent().appending(path: "managed", directoryHint: .isDirectory)
        let manifest = try Self.manifest(for: app)
        let store = Self.store(root: root, manifest: manifest)

        let installed = try store.install(manifest: manifest, package: app)
        #expect(installed.appURL.path.hasSuffix("com.example.palette/1.2.0/helper.app"))
        #expect(FileManager.default.fileExists(atPath: installed.appURL.appending(path: "Contents/MacOS/palette").path))
        let checked = try store.verify(id: manifest.id)
        #expect(checked.manifest == manifest)
        #expect(try RemoteLayerHelperStore.sha256(of: checked.appURL) == manifest.sha256)
    }

    @Test func teamAndInfoMetadataArePartOfVerification() throws {
        let app = try Self.package()
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let manifest = try Self.manifest(for: app)
        let wrongTeam = Self.store(root: app.deletingLastPathComponent(), manifest: manifest,
                                   inspection: .init(teamID: "FFFFF99999", access: "see", background: true,
                                                     storeID: manifest.id, version: manifest.version, minimumCmuxVersion: "1.0.0"))
        #expect(throws: RemoteLayerHelperStore.Failure.teamMismatch(expected: Self.team, actual: "FFFFF99999")) {
            try wrongTeam.verify(manifest: manifest, package: app)
        }

        let missingMinimum = Self.store(root: app.deletingLastPathComponent(), manifest: manifest,
                                        inspection: .init(teamID: Self.team, access: "see", background: true,
                                                          storeID: manifest.id, version: manifest.version, minimumCmuxVersion: nil))
        #expect(throws: RemoteLayerHelperStore.Failure.minimumVersion(required: "", current: "2.0.0")) {
            try missingMinimum.verify(manifest: manifest, package: app)
        }
    }

    @Test func minimumVersionChecksumAndNotarizationFailClosed() throws {
        let app = try Self.package()
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let manifest = try Self.manifest(for: app)
        let tooOld = Self.store(root: app.deletingLastPathComponent(), manifest: manifest, current: "0.9.0",
                                inspection: .init(teamID: Self.team, access: "see", background: true,
                                                  storeID: manifest.id, version: manifest.version, minimumCmuxVersion: "1.0.0"))
        #expect(throws: RemoteLayerHelperStore.Failure.minimumVersion(required: "1.0.0", current: "0.9.0")) {
            try tooOld.verify(manifest: manifest, package: app)
        }

        var badHash = manifest
        badHash.sha256 = String(repeating: "0", count: 64)
        let store = Self.store(root: app.deletingLastPathComponent(), manifest: badHash)
        #expect(throws: RemoteLayerHelperStore.Failure.checksumMismatch(expected: badHash.sha256,
                                                                         actual: manifest.sha256)) {
            try store.verify(manifest: badHash, package: app)
        }

        var notNotarized = manifest
        notNotarized.notarized = false
        let unnotarized = Self.store(root: app.deletingLastPathComponent(), manifest: notNotarized)
        #expect(throws: RemoteLayerHelperStore.Failure.notNotarized) {
            try unnotarized.verify(manifest: notNotarized, package: app)
        }
    }

    @Test func revocationDisablesAnAlreadyInstalledHelper() throws {
        let app = try Self.package()
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let manifest = try Self.manifest(for: app)
        let store = Self.store(root: app.deletingLastPathComponent(), manifest: manifest)
        _ = try store.install(manifest: manifest, package: app)
        #expect(try store.isRevoked(manifest) == false)
        try store.revoke(.init(id: manifest.id))
        #expect(try store.isRevoked(manifest))
        #expect(throws: RemoteLayerHelperStore.Failure.revoked) {
            try store.verify(id: manifest.id)
        }
        #expect(FileManager.default.fileExists(atPath: store.root.appending(path: manifest.id).path))
    }
}

private extension RemoteLayerHelperStore.Manifest {
    nonisolated func withDownloadURL(_ url: URL) -> Self {
        .init(id: id, name: name, developerTeamID: developerTeamID, version: version, downloadURL: url,
              sha256: sha256, notarized: notarized)
    }
}
#endif
