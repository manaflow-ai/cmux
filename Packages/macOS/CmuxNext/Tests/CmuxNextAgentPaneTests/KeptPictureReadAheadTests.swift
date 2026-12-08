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
}
