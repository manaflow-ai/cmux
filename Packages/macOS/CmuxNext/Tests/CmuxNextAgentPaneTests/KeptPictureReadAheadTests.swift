import AppKit
import CmuxNextDesign
import Foundation
import os
import Testing
@testable import CmuxNextAgentPane

/// 2026-12-07: a released chat's kept picture lives in a file once it is written. The pane that showed the chat again
/// was handed an image made from that file on the main thread (the file opened there), and its pixels were decoded
/// where the image was first drawn: the main thread again, a page's worth of them, in the frame of the tab switch.
///
/// A kept picture is handed out as a finished bitmap. Its file is read and decoded off the main thread, ahead of the
/// ask when it can be, and a pane whose picture is not ready gets nothing in that turn and hears when it is.
@MainActor @Suite(.serialized)
struct KeptPictureReadAheadTests {
    /// Records where each file read ran.
    private nonisolated final class ReadProbe: Sendable {
        private let onMain = OSAllocatedUnfairLock<[Bool]>(initialState: [])

        /// Whether each read so far ran on the main thread, in order.
        var reads: [Bool] { onMain.withLock { $0 } }

        /// Reads the files on disk through this probe.
        var reader: LaunchFileReader {
            LaunchFileReader { [self] url, maximumBytes in
                onMain.withLock { $0.append(Thread.isMainThread) }
                guard let data = try? Data(contentsOf: url), data.count <= maximumBytes else { return nil }
                return data
            }
        }
    }

    /// An opaque bitmap of 8 by 8 pixels: an opaque page's picture at two pixels a point.
    private static func bitmap() throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return try #require(context.makeImage())
    }

    private static let size = NSSize(width: 4, height: 4)

    /// Whether `image` is a finished bitmap: one an encoded file backs (ImageIO's) says what it was read from, and
    /// decodes where it is first drawn.
    private static func isBitmap(_ image: NSImage) -> Bool {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil).map { $0.utType == nil } ?? false
    }

    /// The pane's ask for `key`: its picture now, or, when the store says it is still being read, the picture once
    /// the store told the pane that it is ready.
    private static func ask(_ images: AgentPaneLaunchImages, _ key: String) async -> NSImage? {
        if let picture = images.take(key, size: size) { return picture }
        let (ready, signal) = AsyncStream.makeStream(of: Void.self)
        guard images.whenReadEnds(key, { signal.yield() }) else { return nil }
        for await _ in ready { break }
        return images.take(key, size: size)
    }

    /// 2026-12-07: a released chat shown again got an image its file backs, made on the main thread and decoded at
    /// its first draw. The picture a pane is handed is a finished bitmap, and nothing read its file on the main thread.
    @Test(.timeLimit(.minutes(1))) func aKeptPictureWhoseFileIsWrittenIsHandedOutAsAFinishedBitmap() async throws {
        let probe = ReadProbe()
        let images = AgentPaneLaunchImages(directory: nil, reader: probe.reader)
        #expect(await images.hold("tab_chat", try Self.bitmap(), size: Self.size, appearance: nil))
        await images.heldFramesSettled() // written: the store keeps the file, not the picture's bytes

        let picture = try #require(await Self.ask(images, "tab_chat"), "the pane got no picture for its released chat")
        #expect(Self.isBitmap(picture), "the pane was handed an image its file backs: it decodes at its first draw, on the main thread")
        #expect(!probe.reads.contains(true), "a kept picture's file was read on the main thread")
    }

    /// The same for a chat released long ago, whose picture is not among the few kept decoded: the ask does not open
    /// its file. The pane gets nothing in that turn, hears when the picture is read, and then gets a finished bitmap,
    /// read once, off the main thread.
    @Test(.timeLimit(.minutes(1))) func aPictureNotKeptDecodedIsReadOffTheMainThreadAndThePaneHearsWhenItIsReady() async throws {
        let probe = ReadProbe()
        let images = AgentPaneLaunchImages(directory: nil, reader: probe.reader)
        // More released chats than pictures are kept decoded: the first one's is a file only.
        for index in 0..<24 {
            #expect(await images.hold("tab_\(index)", try Self.bitmap(), size: Self.size, appearance: nil))
        }
        await images.heldFramesSettled()

        let picture = try #require(await Self.ask(images, "tab_0"), "the pane got no picture for a chat released long ago")
        #expect(Self.isBitmap(picture), "the pane was handed an image its file backs: it decodes at its first draw, on the main thread")
        #expect(probe.reads == [false], "the kept picture's file was not read once, off the main thread: \(probe.reads)")
        #expect(images.take("tab_0", size: Self.size) == nil, "the picture was handed out twice")
    }

    /// Ahead of the switch: the released tabs a person can switch to next are read before any pane asks, off the
    /// main thread, and the ask is then answered in its own turn.
    @Test(.timeLimit(.minutes(1))) func aPicturePreparedAheadIsHandedOutInTheTurnItIsAskedFor() async throws {
        let probe = ReadProbe()
        let images = AgentPaneLaunchImages(directory: nil, reader: probe.reader)
        for index in 0..<24 {
            #expect(await images.hold("tab_\(index)", try Self.bitmap(), size: Self.size, appearance: nil))
        }
        await images.heldFramesSettled()

        images.prepare(["tab_0", "tab_1"])
        await images.readAheadSettled()
        let picture = try #require(images.take("tab_0", size: Self.size), "a picture prepared ahead was not ready when its pane asked")
        #expect(Self.isBitmap(picture))
        #expect(images.take("tab_1", size: Self.size) != nil, "the second prepared picture was not ready")
        #expect(probe.reads == [false, false], "the prepared pictures were not each read once, off the main thread: \(probe.reads)")
    }

    /// What became of each kept picture is counted, so a released chat that came back without its picture can be
    /// told from one whose picture was read late: kept, found at once, found a file only and read, or not matched.
    @Test(.timeLimit(.minutes(1))) func whatBecomesOfAKeptPictureIsCounted() async throws {
        let images = AgentPaneLaunchImages(directory: nil)
        for index in 0..<24 {
            #expect(await images.hold("tab_\(index)", try Self.bitmap(), size: Self.size, appearance: nil))
        }
        await images.heldFramesSettled()
        #expect(images.take("tab_23", size: NSSize(width: 9, height: 9)) == nil)  // another pane size: stays kept
        #expect(images.take("tab_23", size: Self.size, appearance: .darkAqua) == nil)  // another look: stays kept
        #expect(images.take("tab_23", size: Self.size) != nil)  // kept decoded: at once
        #expect(await Self.ask(images, "tab_0") != nil)  // a file only: read, then handed out
        #expect(images.keptPictureEvents == ["kept": 24, "other-area": 1, "other-look": 1, "found": 2, "reading": 1, "read": 1],
                "\(images.keptPictureEvents)")
    }

    /// The caller passes every other tab of its pane, released or not: a tab with no kept picture does not use up
    /// one of the few places.
    @Test(.timeLimit(.minutes(1))) func preparingSkipsTheTabsThatKeepNoPicture() async throws {
        let probe = ReadProbe()
        let images = AgentPaneLaunchImages(directory: nil, reader: probe.reader)
        for index in 0..<24 {
            #expect(await images.hold("tab_\(index)", try Self.bitmap(), size: Self.size, appearance: nil))
        }
        await images.heldFramesSettled()

        images.prepare((0..<20).map { "tab_live_\($0)" } + ["tab_0"])
        await images.readAheadSettled()
        #expect(images.take("tab_0", size: Self.size) != nil, "a released tab behind twenty live ones was not prepared")
        #expect(probe.reads == [false], "the one kept picture was not read once, off the main thread: \(probe.reads)")
    }

    /// A pane that asked and then lost its picture (the tab closed, or its live page showed) still hears that the
    /// read ended, and the picture read for it is not kept.
    @Test(.timeLimit(.minutes(1))) func aPictureDroppedWhileItIsReadIsNotKept() async throws {
        let images = AgentPaneLaunchImages(directory: nil)
        for index in 0..<24 {
            #expect(await images.hold("tab_\(index)", try Self.bitmap(), size: Self.size, appearance: nil))
        }
        await images.heldFramesSettled()
        await images.readAheadSettled()
        let before = images.readyCounts.count

        #expect(images.take("tab_0", size: Self.size) == nil, "setup: the first chat's picture was still kept decoded")
        let (heard, signal) = AsyncStream.makeStream(of: Void.self)
        #expect(images.whenReadEnds("tab_0") { signal.yield() }, "the pane was not told that its picture is being read")
        images.drop("tab_0")
        for await _ in heard { break }
        #expect(images.take("tab_0", size: Self.size) == nil, "a dropped picture was handed out")
        #expect(images.readyCounts.count == before, "the picture read for a dropped chat was kept decoded")
        #expect(images.readyCounts.reading == 0)
    }

    /// A session of 1,500 workspaces releases a chat's page in each. Every one keeps its picture as a file, and no
    /// more of them than the stated ceiling are ever decoded in memory: as they are kept, when every tab is prepared
    /// at once, and as panes ask for them.
    @Test(.timeLimit(.minutes(3))) func aSessionOf1500ReleasedChatsNeverHoldsMoreDecodedPicturesThanTheCeiling() async throws {
        let images = AgentPaneLaunchImages(directory: nil)
        let limits = AgentPaneLaunchImages.readyLimits
        let keys = (0..<1500).map { "tab_\($0)" }
        var most = (count: 0, bytes: 0, reading: 0)
        func note() {
            let now = images.readyCounts
            most = (max(most.count, now.count), max(most.bytes, now.bytes), max(most.reading, now.reading))
        }
        for key in keys {
            #expect(await images.hold(key, try Self.bitmap(), size: Self.size, appearance: nil))
            note()
        }
        await images.heldFramesSettled()
        #expect(images.heldFrameCounts.count == keys.count, "a released chat lost its picture: \(images.heldFrameCounts.count) of \(keys.count) kept")
        #expect(images.readyCounts.count == limits.count, "the chats released last are not kept decoded")

        images.prepare(keys)
        note()
        await images.readAheadSettled()
        note()
        for key in keys.prefix(200) {
            #expect(await Self.ask(images, key) != nil, "\(key)'s pane got no picture")
            note()
        }
        await images.readAheadSettled()
        note()
        #expect(most.count <= limits.count, "\(most.count) pictures were decoded in memory at once; the ceiling is \(limits.count)")
        #expect(most.bytes <= limits.bytes, "\(most.bytes) bytes of decoded pictures were in memory at once; the ceiling is \(limits.bytes)")
        #expect(most.reading <= limits.count, "\(most.reading) pictures were being read ahead at once; the ceiling is \(limits.count)")
    }

    /// The ceiling is of bytes too: with room for three pictures' pixels, no fourth stays decoded, and a picture
    /// larger than the whole ceiling is not kept at all (it could never be handed out).
    @Test(.timeLimit(.minutes(1))) func theCeilingOfDecodedPicturesIsOfTheirBytesToo() async throws {
        let cost = DecodedPictures.cost(try Self.bitmap())
        let roomForThree = AgentPaneLaunchImages(directory: nil, reader: LaunchFileReader(), clock: ContinuousClock(),
                                                 ready: DecodedPictures.Limits(count: 100, bytes: cost * 3))
        for index in 0..<40 {
            #expect(await roomForThree.hold("tab_\(index)", try Self.bitmap(), size: Self.size, appearance: nil))
            #expect(roomForThree.readyCounts.bytes <= cost * 3 && roomForThree.readyCounts.count <= 3)
        }
        #expect(roomForThree.readyCounts.count == 3)
        await roomForThree.heldFramesSettled()
        roomForThree.prepare((0..<40).map { "tab_\($0)" })
        await roomForThree.readAheadSettled()
        #expect(roomForThree.readyCounts.bytes <= cost * 3, "preparing more pictures than fit went over the ceiling of bytes")

        let noRoom = AgentPaneLaunchImages(directory: nil, reader: LaunchFileReader(), clock: ContinuousClock(),
                                           ready: DecodedPictures.Limits(count: 100, bytes: cost - 1))
        #expect(await noRoom.hold("tab_large", try Self.bitmap(), size: Self.size, appearance: nil) == false)
        #expect(noRoom.heldFrameCounts.count == 0, "a picture that can never be handed out was kept")
    }
}
