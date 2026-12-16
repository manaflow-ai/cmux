import Foundation
import Testing
@testable import CmuxMobileArtifacts

/// Chief's pictures and the file previews each have a limit of their own on this phone's disk.
/// Before, both were kept in one folder under one limit with one eviction pass, so previews opened
/// from an agent chat or a terminal pushed Chief's pictures off the phone, and the other way round.
@Suite struct KeptFilesOwnLimitTests {
    /// One phone's Caches folder. Each ``launch()`` wires the kept files over it as the app does.
    struct Phone {
        let caches = FileManager.default.temporaryDirectory.appendingPathComponent("kept-files-test-\(UUID().uuidString)")
        func launch() -> KeptFiles { KeptFiles(caches: caches, limitBytes: 10, largestBytes: 10) }
        func remove() { try? FileManager.default.removeItem(at: caches) }
    }

    static let chief = "user_a|mac_1|chief"
    static let agent = "user_a|mac_1|agent:s1:/repo"

    private func bytes(_ value: UInt8) -> Data { Data(repeating: value, count: 4) }
    private func hash(_ value: UInt8) -> String { String(repeating: String(format: "%02x", value), count: 32) }

    /// Previews filled to their limit evict no picture of Chief's.
    @Test func fullPreviewsEvictNoPicture() {
        let phone = Phone()
        defer { phone.remove() }
        let files = phone.launch()
        files.attachments.keep(bytes(1), scope: Self.chief, hash: hash(1))
        for value: UInt8 in 2...6 {
            files.previews.keep(scope: Self.agent, path: "/repo/\(value).png", tag: "t\(value)", data: bytes(value))
        }
        #expect(files.attachments.data(scope: Self.chief, hash: hash(1)) == bytes(1))
        #expect(files.previews.byteCount == 8)
        #expect(files.previews.kept(scope: Self.agent, path: "/repo/6.png") != nil)
        #expect(files.previews.kept(scope: Self.agent, path: "/repo/2.png") == nil)
    }

    /// Chief's pictures filled to their limit evict no preview.
    @Test func fullPicturesEvictNoPreview() {
        let phone = Phone()
        defer { phone.remove() }
        let files = phone.launch()
        files.previews.keep(scope: Self.agent, path: "/repo/a.png", tag: "t", data: bytes(1))
        for value: UInt8 in 2...6 {
            files.attachments.keep(bytes(value), scope: Self.chief, hash: hash(value))
        }
        #expect(files.previews.kept(scope: Self.agent, path: "/repo/a.png") != nil)
        #expect(files.attachments.byteCount == 8)
        #expect(files.attachments.holds(scope: Self.chief, hash: hash(6)))
        #expect(!files.attachments.holds(scope: Self.chief, hash: hash(2)))
    }

    /// Each store alone honours its limit, and both may be full at once.
    @Test func eachHonoursItsOwnLimit() {
        let phone = Phone()
        defer { phone.remove() }
        let files = phone.launch()
        for value: UInt8 in 1...5 {
            files.previews.keep(scope: Self.agent, path: "/repo/\(value).png", tag: "t\(value)", data: bytes(value))
            files.attachments.keep(bytes(value), scope: Self.chief, hash: hash(value))
        }
        #expect(files.previews.byteCount == 8)
        #expect(files.attachments.byteCount == 8)
        // One file over the largest allowed is kept by neither.
        let large = Data(repeating: 9, count: 11)
        files.previews.keep(scope: Self.agent, path: "/repo/large", tag: "t", data: large)
        files.attachments.keep(large, scope: Self.chief, hash: hash(9))
        #expect(files.previews.byteCount == 8)
        #expect(files.attachments.byteCount == 8)
    }

    /// A picture kept before the stores were split (in the previews' folder) is still shown with
    /// no read from the Mac, and from then on counts to Chief's limit only: moved, never copied.
    @Test func aPictureKeptBeforeTheSplitMovesToChiefsStore() {
        let phone = Phone()
        defer { phone.remove() }
        // The app before the split: Chief's pictures among the previews.
        let before = phone.launch()
        KeptAttachmentCopies(cache: before.previews).keep(bytes(1), scope: Self.chief, hash: hash(1))
        before.previews.keep(scope: Self.agent, path: "/repo/a.png", tag: "t", data: bytes(2))
        #expect(before.previews.byteCount == 8)

        let files = phone.launch()
        #expect(files.attachments.data(scope: Self.chief, hash: hash(1)) == bytes(1))
        #expect(files.attachments.byteCount == 4)
        #expect(files.previews.byteCount == 4)
        #expect(files.previews.kept(scope: Self.agent, path: "/repo/a.png") != nil)
        // Previews filled to their limit no longer reach it, at this launch or the next.
        for value: UInt8 in 3...6 {
            files.previews.keep(scope: Self.agent, path: "/repo/\(value).png", tag: "t\(value)", data: bytes(value))
        }
        #expect(phone.launch().attachments.data(scope: Self.chief, hash: hash(1)) == bytes(1))
    }

    /// A picture kept before the split and kept again after it (the same bytes, read or sent
    /// again) is on disk once.
    @Test func aPictureKeptAgainAfterTheSplitIsCountedOnce() {
        let phone = Phone()
        defer { phone.remove() }
        let before = phone.launch()
        KeptAttachmentCopies(cache: before.previews).keep(bytes(1), scope: Self.chief, hash: hash(1))

        let files = phone.launch()
        files.attachments.keep(bytes(1), scope: Self.chief, hash: hash(1))
        #expect(files.attachments.byteCount == 4)
        #expect(files.previews.byteCount == 0)
        #expect(files.attachments.data(scope: Self.chief, hash: hash(1)) == bytes(1))
    }

    /// Sign-out leaves no picture in either folder: not one kept after the split, and not one
    /// from before it that was never shown again.
    @Test func signOutLeavesNoPicture() {
        let phone = Phone()
        defer { phone.remove() }
        let before = phone.launch()
        KeptAttachmentCopies(cache: before.previews).keep(bytes(1), scope: Self.chief, hash: hash(1))
        let files = phone.launch()
        files.attachments.keep(bytes(2), scope: Self.chief, hash: hash(2))
        files.attachments.clear()
        let after = phone.launch()
        #expect(!after.attachments.holds(scope: Self.chief, hash: hash(1)))
        #expect(!after.attachments.holds(scope: Self.chief, hash: hash(2)))
        #expect(after.attachments.byteCount == 0)
        #expect(after.previews.byteCount == 0)
    }
}
