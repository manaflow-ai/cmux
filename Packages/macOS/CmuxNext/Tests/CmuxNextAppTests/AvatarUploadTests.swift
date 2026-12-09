@testable import CmuxNextFloating
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// Leo 2026-10-26: "have guys make their own and then, like, upload their own if they have things
/// from elsewhere for the avatars." The store of the agent avatars' uploads: a still or a moving
/// GIF checked against the limits, drawn down, kept per key on this Mac only, found again at the next
/// launch, and removed on Remove. Every picture here is drawn by the test.
@MainActor @Suite(.serialized) struct AvatarUploadTests {
    static let session = "sess-1"

    /// A temporary folder the test removes.
    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cnc-avatar-uploads-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A synthetic picture: `frames` flat colors of `width` x `height`, written as `type`.
    static func picture(_ type: UTType, width: Int, height: Int, frames: Int = 1, in folder: URL) throws -> URL {
        let file = folder.appending(path: "synthetic-\(UUID().uuidString).\(type.preferredFilenameExtension ?? "img")")
        let destination = try #require(CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, frames, nil))
        for index in 0..<frames {
            let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(red: CGFloat(index % 2), green: 0.5, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let frame: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.25]]
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), frame as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))
        return file
    }

    static func pixels(_ file: URL) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let header = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return (header[kCGImagePropertyPixelWidth] as? Int ?? 0, header[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }

    @Test func aLargeStillIsDrawnDownAndKeptAcrossLaunches() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let uploads = AvatarUploads(folder: folder.appending(path: "uploads"))
        let key = AvatarUploads.key(agent: Self.session)
        try await uploads.store(from: Self.picture(.png, width: 1600, height: 900, in: folder), for: key)
        let upload = try #require(uploads.uploads[key])
        #expect(upload.file == upload.still, "a still has no moving file")
        #expect(uploads.image(at: upload.still)?.width == AvatarUploads.stillSide, "decoded before it is published")
        let (width, height) = try #require(Self.pixels(upload.still))
        #expect(max(width, height) == AvatarUploads.stillSide)
        #expect(upload.still.path.hasPrefix(folder.path), "kept in the uploads folder only")
        // The next launch finds it as it was left.
        let again = AvatarUploads(folder: folder.appending(path: "uploads"))
        await Self.until { again.uploads[key] != nil }
        #expect(again.uploads[key] == upload)
        #expect(again.image(at: upload.still) != nil)
    }

    @Test func aRemovalThenAnUploadKeepsTheUpload() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let uploads = AvatarUploads(folder: folder.appending(path: "uploads"))
        let key = AvatarUploads.key(agent: Self.session)
        try await uploads.store(from: Self.picture(.png, width: 64, height: 64, in: folder), for: key)
        uploads.remove(key)
        try await uploads.store(from: Self.picture(.png, width: 80, height: 80, in: folder), for: key)
        let upload = try #require(uploads.uploads[key])
        // The removal ran first, in order: the newer upload's files are still there for the next launch.
        let again = AvatarUploads(folder: folder.appending(path: "uploads"))
        await Self.until { again.uploads[key] != nil }
        #expect(again.uploads[key] == upload)
        #expect(Self.pixels(upload.still)?.0 == 80)
    }

    @Test func onlyKeysTheStoreMakesNameAFolder() async throws {
        #expect(AvatarUploads.isKey(AvatarUploads.key(agent: "../sess-1/..")))
        #expect(AvatarUploads.isKey(AvatarUploads.key(agent: "sess-1")))
        for bad in ["", "chief-", "../outside", "chief-../x", "chief-a/b", "agent-.", "other-x"] {
            #expect(!AvatarUploads.isKey(bad), "\(bad)")
        }
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let uploads = AvatarUploads(folder: folder.appending(path: "uploads"))
        let file = try Self.picture(.png, width: 32, height: 32, in: folder)
        await #expect(throws: AvatarUploads.Refusal.unsaved) { try await uploads.store(from: file, for: "../outside") }
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "outside").path))

        // An uploads folder that is a link is never written through either.
        let linkedRoot = folder.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: folder.appending(path: "elsewhere-root"))
        try FileManager.default.createDirectory(at: folder.appending(path: "elsewhere-root"), withIntermediateDirectories: true)
        await #expect(throws: AvatarUploads.Refusal.unsaved) {
            try await AvatarUploads(folder: linkedRoot).store(from: file, for: AvatarUploads.key(agent: Self.session))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "elsewhere-root").path).isEmpty)

        // A key's folder that is a link to another folder is never written through.
        let elsewhere = folder.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appending(path: "uploads"), withIntermediateDirectories: true)
        let key = AvatarUploads.key(agent: Self.session)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "uploads").appending(path: key), withDestinationURL: elsewhere)
        await #expect(throws: AvatarUploads.Refusal.unsaved) { try await uploads.store(from: file, for: key) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    @Test func aRefusedUploadAfterAGoodOneKeepsTheGoodOne() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let uploads = AvatarUploads(folder: folder.appending(path: "uploads"))
        let key = AvatarUploads.key(agent: Self.session)
        let good = try Self.picture(.png, width: 50, height: 50, in: folder)
        let bad = folder.appending(path: "bad.png")
        try Data("not a picture".utf8).write(to: bad)
        // Both begin before either lands: the refused one is the newer.
        let first = Task { try await uploads.store(from: good, for: key) }
        let second = Task { try await uploads.store(from: bad, for: key) }
        try await first.value
        await #expect(throws: AvatarUploads.Refusal.unreadable) { try await second.value }
        #expect(uploads.uploads[key].flatMap { Self.pixels($0.still)?.0 } == 50)
    }

    /// The orders of (the launch listing, an upload, a removal) the person can make in, every one:
    /// what shows, and what the next launch finds, is the newest intent's.
    @Test func theNewestIntentWinsInEveryOrderAroundTheLaunchListing() async throws {
        enum Step: CaseIterable { case listing, upload, removal }
        func orders(_ steps: [Step]) -> [[Step]] {
            steps.count <= 1 ? [steps] : steps.indices.flatMap { index in
                var rest = steps
                let first = rest.remove(at: index)
                return orders(rest).map { [first] + $0 }
            }
        }
        let key = AvatarUploads.key(agent: Self.session)
        for order in orders(Step.allCases) {
            let folder = try Self.folder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let root = folder.appending(path: "uploads")
            try await AvatarUploads(folder: root).store(from: Self.picture(.png, width: 40, height: 40, in: folder), for: key)
            let next = try Self.picture(.png, width: 60, height: 60, in: folder)
            let uploads = AvatarUploads(folder: root)  // its listing starts now
            // What the person asked for, in order: the last launch's upload first.
            var expected: Int? = 40
            var upload: Task<Result<Void, AvatarUploads.Refusal>, Never>?
            for step in order {
                switch step {
                case .listing: await uploads.settled()
                case .upload:
                    upload = uploads.storing(from: next, for: key)
                    expected = 60
                case .removal:
                    uploads.remove(key)
                    expected = nil
                }
            }
            try await upload?.value.get()
            await uploads.settled()
            let again = AvatarUploads(folder: root)
            await again.settled()
            for (store, moment) in [(uploads, "now"), (again, "next launch")] {
                #expect(store.uploads[key].flatMap { Self.pixels($0.still)?.0 } == expected, "\(order) \(moment)")
            }
        }
    }

    @Test func theNewestUploadIsWhatTheNextLaunchFinds() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let uploads = AvatarUploads(folder: folder.appending(path: "uploads"))
        let key = AvatarUploads.key(agent: Self.session)
        try await uploads.store(from: Self.picture(.png, width: 40, height: 40, in: folder), for: key)
        try await uploads.store(from: Self.picture(.png, width: 60, height: 60, in: folder), for: key)
        let again = AvatarUploads(folder: folder.appending(path: "uploads"))
        await Self.until { again.uploads[key] != nil }
        #expect(Self.pixels(try #require(again.uploads[key]).still)?.0 == 60, "the newest upload is the one found")
    }

    @Test func aSmallMovingGIFIsKeptAsGivenAndTheLimitsRefuseTheRest() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let uploads = AvatarUploads(folder: folder.appending(path: "uploads"))
        let key = AvatarUploads.key(agent: Self.session)
        try await uploads.store(from: Self.picture(.gif, width: 64, height: 64, frames: 3, in: folder), for: key)
        let upload = try #require(uploads.uploads[key])
        #expect(upload.file.pathExtension == "gif" && upload.file != upload.still)

        let refusals: [(URL, AvatarUploads.Refusal)] = [
            (try Self.picture(.gif, width: 300, height: 300, frames: 2, in: folder), .gifTooBig),
            (try Self.picture(.png, width: 9000, height: 10, in: folder), .tooManyPixels),
        ]
        let text = folder.appending(path: "notes.png")
        try Data("not a picture".utf8).write(to: text)
        for (file, reason) in refusals + [(text, .unreadable)] {
            await #expect(throws: reason) { try await uploads.store(from: file, for: key) }
        }
        #expect(uploads.uploads[key] == upload, "a refused upload leaves the one before")
        #expect(!AvatarUploads.Refusal.gifTooBig.message.isEmpty)
    }

    /// Waits for `condition` up to a deadline: the uploads and settings change on other tasks.
    static func until(_ condition: () -> Bool, within timeout: Duration = .seconds(5)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
