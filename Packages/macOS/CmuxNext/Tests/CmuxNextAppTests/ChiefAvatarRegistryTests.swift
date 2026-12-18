@testable import CmuxNextHome
@testable import CmuxNextHomeEngine
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// The daemon's Chief registry is the one source of truth for a Chief's picture: a picture set
/// with the `profile` or `chiefs` tool (`chief.profile.avatar.set`) shows in the Home list, the
/// app's Choose Picture… and Use Default Picture write through the registry, and a picture still
/// named in a Chief's `optchat/profile.json` moves to the registry once, with a backup.
@Suite struct ChiefAvatarRegistryTests {
    /// The daemon's avatar store as the tools and the app see it.
    actor FakeRegistry: ChiefAvatarRegistry {
        var pictures: [String: ChiefAvatarPicture] = [:]
        var sets = 0
        var reachable = true
        var downloadsFail = false

        func failDownloads() { downloadsFail = true }

        func unreachable() { reachable = false }

        func pictureRefs() async throws -> [String: String] {
            guard reachable else { throw CocoaError(.fileReadUnknown) }
            return pictures.mapValues(\.sha256)
        }

        func picture(of chief: String) async throws -> ChiefAvatarPicture? {
            guard reachable, !downloadsFail else { throw CocoaError(.fileReadUnknown) }
            return pictures[chief]
        }

        func setPicture(_ picture: ChiefAvatarPicture, of chief: String) async throws {
            guard reachable else { throw CocoaError(.fileWriteUnknown) }
            sets += 1
            pictures[chief] = picture
        }

        func clearPicture(of chief: String) async throws {
            guard reachable else { throw CocoaError(.fileWriteUnknown) }
            pictures[chief] = nil
        }
    }

    static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-chief-avatar-registry-\(UUID().uuidString)",
                                                                                isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A square PNG's bytes.
    static func png(side: Int = 64) throws -> Data {
        let url = try folder().appendingPathComponent("p.png")
        try ChiefPictureFilesTests.picture(.png, width: side, height: side, to: url)
        return try Data(contentsOf: url)
    }

    static func files(_ home: URL, _ chief: String) -> HomeChiefFiles {
        HomeChiefFiles(muxHome: ChiefHome.brainHome(muxHome: home, chief: chief == "agent_mux" ? nil : chief))
    }

    @Test func aRegistryErrorKeepsTheCachedPhotoButAnExplicitResetClearsIt() async throws {
        let home = try Self.folder(), cache = try Self.folder()
        let registry = FakeRegistry()
        let avatars = HomeChiefAvatars(muxHome: home, registry: registry, cache: cache)
        let picture = ChiefAvatarPicture(mediaType: "image/png", data: try Self.png())
        try await registry.setPicture(picture, of: "agent_mux")
        let cached = await avatars.read(chiefs: ["agent_mux"])
        try #require(cached["agent_mux"] != nil)
        try await registry.setPicture(.init(mediaType: "image/png", data: try Self.png(side: 128)), of: "agent_mux")
        await registry.failDownloads()
        let interrupted = await avatars.read(chiefs: ["agent_mux"], retaining: cached)
        #expect(interrupted == cached)
        try await registry.clearPicture(of: "agent_mux")
        let cleared = await avatars.read(chiefs: ["agent_mux"], retaining: cached)
        #expect(cleared.isEmpty)
        await registry.unreachable()
        let offline = await avatars.read(chiefs: ["agent_mux"], retaining: cached)
        #expect(offline == cached)
    }

    @Test func theHeaderFollowsReplacementAndResetInTheSameRegistry() async throws {
        let home = try Self.folder(), cache = try Self.folder()
        let registry = FakeRegistry()
        let avatars = HomeChiefAvatars(muxHome: home, registry: registry, cache: cache)
        for side in [64, 128] {
            let bytes = try Self.png(side: side)
            try await registry.setPicture(.init(mediaType: "image/png", data: bytes), of: "agent_mux")
            let face = await avatars.read(chief: "agent_mux")
            let header = await HomeChiefAvatars.headerAvatar(face: face)
            #expect(header.picture == bytes)
        }
        try await registry.clearPicture(of: "agent_mux")
        let reset = await avatars.headerAvatar(chief: "agent_mux")
        #expect(reset.picture == nil && reset.text == nil)
    }

    @Test func aPictureSetWithAToolShowsInTheHomeList() async throws {
        let home = try Self.folder(), cache = try Self.folder()
        let registry = FakeRegistry()
        let bytes = try Self.png()
        // What `profile` / `chiefs` with avatar_path does: chief.profile.avatar.set on the daemon.
        try await registry.setPicture(ChiefAvatarPicture(mediaType: "image/png", data: bytes), of: "agent_scout01")

        let avatars = HomeChiefAvatars(muxHome: home, registry: registry, cache: cache)
        let shown = await avatars.read(chiefs: ["agent_mux", "agent_scout01"])
        guard case .picture(let url)? = shown["agent_scout01"] else {
            Issue.record("the tool's picture does not show: \(shown)")
            return
        }
        #expect(try Data(contentsOf: url) == bytes)
        #expect(shown["agent_mux"] == nil, "another Chief took Scout's picture")
    }

    @Test func choosePictureAndUseDefaultWriteThroughTheRegistry() async throws {
        let home = try Self.folder(), cache = try Self.folder(), source = try Self.folder()
        let registry = FakeRegistry()
        let avatars = HomeChiefAvatars(muxHome: home, registry: registry, cache: cache)
        let photo = source.appendingPathComponent("photo.jpg")
        try ChiefPictureFilesTests.picture(.jpeg, width: 3000, height: 2000, to: photo)

        try await avatars.setPicture(from: photo, chief: "agent_scout01")
        let stored = try #require(await registry.pictures["agent_scout01"])
        #expect(stored.mediaType == "image/png")
        let drawn = try #require(CGImageSourceCreateWithData(stored.data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(max(drawn.width, drawn.height) == 512)
        #expect(Self.files(home, "agent_scout01").avatar() == nil, "the picture was also kept in profile.json")
        guard case .picture? = await avatars.read(chiefs: ["agent_scout01"])["agent_scout01"] else {
            Issue.record("the chosen picture does not show")
            return
        }

        try await avatars.clearPicture(chief: "agent_scout01")
        #expect(await registry.pictures["agent_scout01"] == nil)
        #expect(await avatars.read(chiefs: ["agent_scout01"]).isEmpty, "Use Default Picture left a picture")
    }

    @Test func aProfilePictureMovesToTheRegistryOnceWithABackup() async throws {
        let home = try Self.folder(), cache = try Self.folder()
        let registry = FakeRegistry()
        let files = Self.files(home, "agent_mux")
        let folder = files.profileFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = try Self.png()
        try bytes.write(to: folder.appendingPathComponent("avatar.png"))
        files.writeAvatar("avatar.png")

        let avatars = HomeChiefAvatars(muxHome: home, registry: registry, cache: cache)
        guard case .picture(let url)? = await avatars.read(chiefs: ["agent_mux"])["agent_mux"] else {
            Issue.record("the old picture does not show")
            return
        }
        #expect(try Data(contentsOf: url) == bytes)
        #expect(await registry.pictures["agent_mux"]?.data == bytes, "the picture did not move to the daemon")
        #expect(files.avatar() == nil, "profile.json still names the picture")
        let backup = folder.appendingPathComponent(HomeChiefAvatars.backupFolder)
        #expect(try Data(contentsOf: backup.appendingPathComponent("avatar.png")) == bytes)
        #expect(FileManager.default.fileExists(atPath: backup.appendingPathComponent("profile.json").path))

        _ = await avatars.read(chiefs: ["agent_mux"])
        #expect(await registry.sets == 1, "the picture moved more than once")
    }

    @Test func aTextAvatarStaysInProfileJSON() async throws {
        let home = try Self.folder(), cache = try Self.folder()
        Self.files(home, "agent_scout01").writeAvatar("SC")
        let avatars = HomeChiefAvatars(muxHome: home, registry: FakeRegistry(), cache: cache)
        #expect(await avatars.read(chiefs: ["agent_scout01"]) == ["agent_scout01": .text("SC")])
    }

    /// A new picture saved in Settings > Chief (or by a tool or the CLI) writes the registry alone, so the
    /// Chief's profile.json can still name an older picture. The next launch reads Home's header and list
    /// before the daemon answers: they show the registry's picture, never that old one (cmux 2.0.0 build 117).
    @Test func aPictureSavedInSettingsShowsAfterARelaunchBeforeTheDaemonAnswers() async throws {
        let home = try Self.folder(), cache = try Self.folder()
        let registry = FakeRegistry()
        let files = Self.files(home, "agent_mux")
        let folder = files.profileFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = try Self.png(side: 32), new = try Self.png(side: 48)
        try old.write(to: folder.appendingPathComponent("avatar.png"))
        files.writeAvatar("avatar.png")
        // Settings > Chief: chief.profile.avatar.set on the daemon; profile.json is not touched.
        try await registry.setPicture(ChiefAvatarPicture(mediaType: "image/png", data: new), of: "agent_mux")

        let avatars = HomeChiefAvatars(muxHome: home, registry: registry, cache: cache)
        guard case .picture(let url)? = await avatars.read(chief: "agent_mux") else {
            Issue.record("the new picture does not show")
            return
        }
        #expect(try Data(contentsOf: url) == new)

        // The next launch: the header and the list read before the daemon answers.
        await registry.unreachable()
        #expect(await avatars.headerAvatar(chief: "agent_mux").picture == new, "the header shows the old picture after a relaunch")
        guard case .picture(let listed)? = await avatars.read(chief: "agent_mux") else {
            Issue.record("the list lost the picture after a relaunch")
            return
        }
        #expect(try Data(contentsOf: listed) == new, "the list shows the old picture after a relaunch")
        #expect(files.avatar() == "avatar.png", "a read changed the Chief's profile.json")
    }

    /// Use Default Picture (or a tool's clear) while the app runs: the next launch, before the daemon
    /// answers, does not bring the cleared picture back.
    @Test func aClearedPictureStaysClearedAfterARelaunch() async throws {
        let home = try Self.folder(), cache = try Self.folder()
        let registry = FakeRegistry()
        try await registry.setPicture(ChiefAvatarPicture(mediaType: "image/png", data: try Self.png()), of: "agent_scout01")
        let avatars = HomeChiefAvatars(muxHome: home, registry: registry, cache: cache)
        guard case .picture? = await avatars.read(chief: "agent_scout01") else {
            Issue.record("the picture does not show")
            return
        }
        try await registry.clearPicture(of: "agent_scout01")
        #expect(await avatars.read(chief: "agent_scout01") == nil)
        await registry.unreachable()
        #expect(await avatars.read(chief: "agent_scout01") == nil, "the cleared picture came back")
    }

    @Test func anUnreachableDaemonKeepsTheOldPictureAndMovesNothing() async throws {
        let home = try Self.folder(), cache = try Self.folder()
        let registry = FakeRegistry()
        await registry.unreachable()
        let files = Self.files(home, "agent_mux")
        let folder = files.profileFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.png().write(to: folder.appendingPathComponent("avatar.png"))
        files.writeAvatar("avatar.png")

        let avatars = HomeChiefAvatars(muxHome: home, registry: registry, cache: cache)
        guard case .picture? = await avatars.read(chiefs: ["agent_mux"])["agent_mux"] else {
            Issue.record("the old picture went away while the daemon was down")
            return
        }
        #expect(files.avatar() == "avatar.png")
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(HomeChiefAvatars.backupFolder).path))
    }
}
