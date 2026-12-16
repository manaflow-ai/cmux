import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The agent chat composer uploads a file or a video as it is attached (its chip's ring), so the
/// prompt links the path the Mac already holds: Send never uploads it a second time.
@Suite struct ComposerUploadAheadTests {
    @Test @MainActor func aFileTheComposerUploadedIsLinkedNotSentAgain() async throws {
        var notes = AgentAttachment(id: "n", kind: .file, name: "notes.md", data: Data("# hi\n".utf8))
        notes.macPath = "/w/.cmux/attachments/phone-1/notes.md"
        var clip = AgentAttachment(id: "c", kind: .file, name: "clip.mov", fileURL: URL(fileURLWithPath: "/nonexistent/clip.mov"),
                                   byteCount: 40 << 20)
        clip.macPath = "/w/.cmux/attachments/phone-1/clip.mov"
        // No link at all: any upload would throw "Connect to Mac".
        let blocks = try await AcpmuxSessionSource.promptBlocks(text: "see", attachments: [notes, clip], link: nil, cwd: "/w",
                                                               macName: "Mac")
        #expect(blocks.count == 3)
        #expect(blocks[1]["resource"]?["uri"]?.stringValue == "file:///w/.cmux/attachments/phone-1/notes.md")
        #expect(blocks[1]["resource"]?["text"]?.stringValue == "# hi\n", "a small text file still goes with its text")
        #expect(blocks[2]["type"]?.stringValue == "resource_link")
        #expect(blocks[2]["uri"]?.stringValue == "file:///w/.cmux/attachments/phone-1/clip.mov")
        #expect(blocks[2]["size"]?.numberValue == Double(40 << 20))
    }

    @Test @MainActor func aFileNotUploadedYetStillUploadsAtSend() async {
        let file = AgentAttachment(id: "f", kind: .file, name: "a.log", data: Data("x".utf8))
        await #expect(throws: (any Error).self, "without a link a file that never uploaded can't go") {
            _ = try await AcpmuxSessionSource.promptBlocks(text: "", attachments: [file], link: nil, cwd: "/w", macName: "Mac")
        }
    }

    @Test func whatUploadsAsItIsAdded() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D])
        #expect(!AgentAttachment(kind: .image, name: "Photo", data: png).uploadsWhenAdded, "an image goes inside the prompt")
        #expect(AgentAttachment(kind: .file, name: "a.log", data: Data("x".utf8)).uploadsWhenAdded)
        #expect(AgentAttachment(kind: .file, name: "clip.mov", fileURL: URL(fileURLWithPath: "/tmp/clip.mov"), byteCount: 9).uploadsWhenAdded)
        #expect(!AgentAttachment(kind: .file, name: "small.pdf", data: Data("%PDF-1.7".utf8)).uploadsWhenAdded,
                "a PDF that fits goes inline as a document")
        #expect(AgentAttachment(kind: .file, name: "big.pdf", fileURL: URL(fileURLWithPath: "/tmp/big.pdf"),
                                byteCount: AgentAttachment.maxDocumentBytes + 1).uploadsWhenAdded)
        #expect(!AgentAttachment(kind: .file, name: "clip.mov", macPath: "/w/clip.mov").uploadsWhenAdded, "on the Mac already")
        #expect(!AgentAttachment(kind: .file, name: "Video").uploadsWhenAdded, "a placeholder Photos is still reading")
    }
}
