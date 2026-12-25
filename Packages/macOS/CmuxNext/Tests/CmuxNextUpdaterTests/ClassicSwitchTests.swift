@testable import CmuxNextUpdater
import CmuxUpdater
import CryptoKit
import Foundation
import Testing

/// Settings > Updates' Switch to cmux Classic: offered only to the app that took Classic's place, the
/// download is opened only when it is the pinned release byte for byte, its app is copied beside the
/// running one only when it is this app's bundle id, Classic's build and this app's team, and the swap
/// keeps the running build so a refused quit puts it back.
struct ClassicSwitchTests {
    private static let bundleID = AppChannelSwitchTarget.stableBundleIdentifier

    private static func identity(_ bundleID: String?, feed: String? = nil) -> UpdateBuildIdentity {
        UpdateBuildIdentity(bundleIdentifier: bundleID, shortVersion: "2.0.0", build: "5000", minimumSystemVersion: nil,
                            infoFeedURL: feed ?? "https://github.com/manaflow-ai/cmux/releases/latest/download/appcast.xml",
                            hasPublicKey: true)
    }

    @Test func offeredOnlyToTheAppThatReplacedClassic() {
        #expect(ClassicRelease.offered(to: Self.identity(Self.bundleID)) != nil)
        #expect(ClassicRelease.offered(to: Self.identity(AppChannelSwitchTarget.nightlyNextBundleIdentifier)) == nil)
        #expect(ClassicRelease.offered(to: Self.identity(AppChannelSwitchTarget.nightlyBundleIdentifier)) == nil)
        #expect(ClassicRelease.offered(to: Self.identity(nil)) == nil)
        // A DEV build lists the row (with its refusal) so it can be pictured; NIGHTLY does not.
        #expect(ClassicRelease.listed(for: Self.identity(AppChannelSwitchTarget.devBundleIdentifier)))
        #expect(!ClassicRelease.listed(for: Self.identity(AppChannelSwitchTarget.nightlyNextBundleIdentifier,
                                                         feed: "https://files.cmux.com/nightly-next/appcast.xml")))
    }

    @Test func thePinnedReleaseIsPerArchitectureOverHTTPS() {
        let arm = ClassicRelease.latest(architecture: .arm64), intel = ClassicRelease.latest(architecture: .x86_64)
        #expect(arm.build == "113" && intel.build == "113")
        #expect(arm.diskImage.scheme == "https" && intel.diskImage.scheme == "https")
        #expect(arm.diskImage.lastPathComponent == "cmux-macos-arm64.dmg")
        #expect(intel.diskImage.lastPathComponent == "cmux-macos-x86_64.dmg")
        #expect(arm.sha256 != intel.sha256)
        for release in [arm, intel] {
            #expect(release.sha256.count == 64 && release.sha256.allSatisfy(\.isHexDigit))
        }
    }

    // MARK: The download

    private nonisolated static let image = Data("cmux Classic disk image".utf8)
    private static func release(_ data: Data = image, build: String = "113") -> ClassicRelease {
        ClassicRelease(version: "0.65.2", build: build, diskImage: URL(string: "https://example.com/cmux-macos-arm64.dmg")!,
                       sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), length: Int64(data.count))
    }

    private struct Volume: AppChannelDownloading, DiskImageMounting {
        let folder: URL
        let bytes: Data
        func download(from url: URL, to destination: URL, progress: @escaping @Sendable (Double?) -> Void) async throws {
            try bytes.write(to: destination)
        }
        func attach(_ image: URL) async throws -> URL { folder }
        func detach(_ mountPoint: URL) async {}
    }

    private struct Inspector: AppSignatureInspecting {
        var team: String
        func inspect(appURL: URL, teamIdentifier: String) throws -> AppSignatureReport {
            let id = Bundle(url: appURL)?.bundleIdentifier
            return AppSignatureReport(bundleIdentifier: id, signingIdentifier: id, teamIdentifier: team, satisfiesDeveloperIDRequirement: true)
        }
    }

    private static func app(at bundle: URL, build: String, bundleID: String = bundleID, marker: String = "") throws {
        let contents = bundle.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleVersion": build, "CFBundleShortVersionString": marker]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
    }

    private static func build(of bundle: URL) -> String? {
        (NSDictionary(contentsOf: bundle.appending(path: "Contents/Info.plist")) as? [String: Any])?["CFBundleVersion"] as? String
    }

    /// Stages Classic beside a fake running app in a fresh folder; returns the error or the staged copy, and the folder's names.
    private static func stage(bytes: Data = image, release: ClassicRelease = release(), imageBuild: String = "113",
                              imageID: String = bundleID, team: String = "TEAM") async throws -> (Result<URL, any Error>, [String], URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "classic-switch-\(UUID().uuidString)", directoryHint: .isDirectory)
        let volume = root.appending(path: "volume", directoryHint: .isDirectory)
        try app(at: volume.appending(path: "cmux.app"), build: imageBuild, bundleID: imageID)
        let applications = root.appending(path: "Applications", directoryHint: .isDirectory)
        let current = applications.appending(path: "cmux.app", directoryHint: .isDirectory)
        try app(at: current, build: "5000")
        let download = ClassicDownload(bundleIdentifier: bundleID, teamID: "TEAM", downloader: Volume(folder: volume, bytes: bytes),
                                       mounter: Volume(folder: volume, bytes: bytes), inspector: Inspector(team: team), temporaryDirectory: root)
        let result: Result<URL, any Error>
        do { result = .success(try await download.stage(release, beside: current)) } catch { result = .failure(error) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: applications.path)) ?? []
        return (result, names.sorted(), root)
    }

    @Test func thePinnedReleaseIsCopiedBesideTheApp() async throws {
        let (result, names, root) = try await Self.stage()
        defer { try? FileManager.default.removeItem(at: root) }
        let staged = try result.get()
        #expect(staged.lastPathComponent.hasPrefix(ClassicDownload.stagedPrefix))
        #expect(Self.build(of: staged) == "113")
        #expect(names.count == 2)
    }

    @Test func otherBytesAnotherBuildAppOrTeamAreNeverCopied() async throws {
        for (bytes, release, imageBuild, imageID, team) in [
            (Data("other bytes".utf8), Self.release(), "113", Self.bundleID, "TEAM"),
            (Self.image, Self.release(Data("other".utf8)), "113", Self.bundleID, "TEAM"),
            (Self.image, Self.release(), "112", Self.bundleID, "TEAM"),
            (Self.image, Self.release(), "113", "com.example.other", "TEAM"),
            (Self.image, Self.release(), "113", Self.bundleID, "OTHER"),
        ] {
            let (result, names, root) = try await Self.stage(bytes: bytes, release: release, imageBuild: imageBuild, imageID: imageID, team: team)
            defer { try? FileManager.default.removeItem(at: root) }
            if case .success = result { Issue.record("staged a disk image that should be refused") }
            #expect(names == ["cmux.app"])
        }
    }

    // MARK: The swap

    @Test func theSwapKeepsTheRunningBuildAndAnUndoPutsItBack() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "classic-swap-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        let staged = root.appending(path: "Applications/\(ClassicDownload.stagedPrefix)x-cmux.app", directoryHint: .isDirectory)
        try Self.app(at: current, build: "5000")
        try Self.app(at: staged, build: "113")
        let store = KeptVersionStore(root: root.appending(path: "versions", directoryHint: .isDirectory), teamID: { _ in "TEAM" })
        try ClassicSwap.perform(current: current, staged: staged, runningBuild: "5000", store: store, limit: 3,
                                record: KeptRecord(build: "5000", teamID: "TEAM"))
        #expect(Self.build(of: current) == "113")
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        #expect(store.list(teams: false).map(\.build) == ["5000"])

        try ClassicSwap.undo(current: current, runningBuild: "5000", store: store)
        #expect(Self.build(of: current) == "5000")
        #expect(store.list(teams: false).map(\.build) == ["5000"])
    }

    @Test func aCopyLeftByACutShortSwitchIsRemovedAtLaunch() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "classic-recover-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appending(path: "cmux.app", directoryHint: .isDirectory)
        try Self.app(at: current, build: "5000")
        try Self.app(at: root.appending(path: "\(ClassicDownload.stagedPrefix)abc-cmux.app"), build: "113")
        #expect(ClassicSwap.recover(current: current).count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["cmux.app"])
    }

    @Test func theDialogAsksWithCancelFirstAndSwitchAsTheDefault() {
        let spec = UpdaterService.classicSwitchDialog(ClassicRelease.latest(architecture: .arm64))
        #expect(spec.buttons.last?.id == UpdaterService.classicSwitchButtonID)
        #expect(spec.lines.count == 3)
    }
}
