import CmuxConversationCore
import Foundation
import Testing
@testable import CmuxMobileChief

/// Lawrence, 2026-12-05: "like if the agent sends me a video". A recording an agent names on a line of its own
/// (a path, a `file://` link, a Markdown link or picture, a code span) plays in the phone's Chief as a video bubble:
/// its first frame and its length, Quick Look plays it on a tap. The phone asks the Mac only for a movie by name
/// in a folder it may serve; the Mac (cmux-mobile-host `local_video`) decides again by the real path and the bytes.
@Suite struct ChiefLocalVideoTests {
    @Test func aRecordingOnItsOwnLineIsAVideo() {
        for line in [
            "/tmp/cmux-record/sidebar-fix.mp4",
            "  /tmp/cmux-record/sidebar-fix.mp4  ",
            "file:///tmp/cmux-record/sidebar-fix.mp4",
            "</tmp/cmux-record/sidebar-fix.mp4>",
            "`/tmp/cmux-record/sidebar-fix.mp4`",
            "[sidebar-fix.mp4](/tmp/cmux-record/sidebar-fix.mp4)",
            "![the recording](/tmp/cmux-record/sidebar-fix.mp4)",
            "![the recording](</tmp/cmux-record/sidebar-fix.mp4>)",
        ] {
            #expect(ChiefLocalVideo.path(inLine: line) == "/tmp/cmux-record/sidebar-fix.mp4", "\(line)")
        }
        #expect(ChiefLocalVideo.path(inLine: "/Users/me/Movies/Demo Take 2.MOV") == "/Users/me/Movies/Demo Take 2.MOV")
        #expect(ChiefLocalVideo.path(inLine: "[clip](/Users/me/Movies/Demo%20Take%202.mov)") == "/Users/me/Movies/Demo Take 2.mov")
        #expect(ChiefLocalVideo.path(inLine: "/private/tmp/a/../b.m4v") == "/private/tmp/b.m4v")
    }

    /// The failing case the decision names: a non-movie and a denied path stay refused (a plain link).
    @Test func aNonMovieOrADeniedPathStaysALink() {
        for line in [
            "/tmp/notes.txt",
            "/tmp/cmux-record/sidebar-fix.webm",
            "/Users/me/.ssh/clip.mp4",
            "/Users/me/.config/gh/clip.mp4",
            "/tmp/a/.gnupg/clip.mov",
            "/Users/me/Library/Keychains/clip.mp4",
            "/tmp/.env.mp4",
            "/tmp/server.key",
            "~/Movies/clip.mp4",
            "Movies/clip.mp4",
            "/etc/clip.mp4",
            "/clip.mp4",
            "https://example.com/clip.mp4",
            "file://host/tmp/clip.mp4",
            "Here it is: /tmp/cmux-record/sidebar-fix.mp4",
            "[a](/tmp/x.mp4) and [b](/tmp/y.mp4)",
            "",
        ] {
            #expect(ChiefLocalVideo.path(inLine: line) == nil, "\(line)")
        }
    }

    @Test func aMessageNamesEachRecordingOnce() {
        let text = "Recorded both:\n/tmp/a.mp4\n\n[again](/tmp/a.mp4)\n/tmp/b.mov\nsee /tmp/c.mp4"
        #expect(ChiefLocalVideo.paths(in: text) == ["/tmp/a.mp4", "/tmp/b.mov"])
    }

    /// The bytes decide too: a text file the Mac renamed `.mp4` is never a movie on the phone.
    @Test func onlyMovieBytesPlay() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = folder.appendingPathComponent("notes.mp4")
        try Data("-----BEGIN OPENSSH PRIVATE KEY-----".utf8).write(to: text)
        #expect(await ChiefMacMovie.read(text) == nil)
        #expect(ChiefLocalVideo.isMovie(Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8)))
        #expect(ChiefLocalVideo.isMovie(Data([0, 0, 0, 0x14]) + Data("ftypqt  ".utf8)))
        #expect(!ChiefLocalVideo.isMovie(Data([0, 0, 0, 0x18]) + Data("ftypM4A ".utf8)))
        #expect(!ChiefLocalVideo.isMovie(Data("# notes".utf8)))
    }

    private func object(_ text: String, author: String) -> [String: Any] {
        ["id": "m1", "seq": 3, "author": author, "created_at": "2026-12-06T10:00:00Z",
         "parts": [["type": "text", "text": text]], "reactions": []]
    }

    @Test func aLoadedRecordingBecomesAVideoBubbleWithItsLength() throws {
        let wire = ChiefWire(identity: .standard)
        let copy = URL(fileURLWithPath: "/var/tmp/copy/sidebar-fix.mp4")
        let movie = ChiefMacMovie(url: copy, byteCount: 1_234_567, duration: 10.2)
        let text = "Recorded the sidebar fix:\n![the recording](/tmp/cmux-record/sidebar-fix.mp4)"
        let message = try #require(wire.message(object(text, author: ChiefIdentity.standard.chiefID), peerReadSeq: 0,
                                                movies: ["/tmp/cmux-record/sidebar-fix.mp4": movie]))
        #expect(message.text == "Recorded the sidebar fix:")
        let video = try #require(message.attachments.first)
        #expect(message.attachments.count == 1)
        #expect(video.kind == .file)
        #expect(video.url == copy)
        #expect(video.file?.name == "sidebar-fix.mp4")
        #expect(video.file?.isMovie == true)
        #expect(video.file?.byteCount == 1_234_567)
        #expect(video.file?.formattedLength == "0:10")
        #expect(message.links.isEmpty, "the recording's line left with its link")
    }

    @Test func aRecordingNotLoadedStaysALink() throws {
        let wire = ChiefWire(identity: .standard)
        let text = "Recorded the sidebar fix:\n/tmp/cmux-record/sidebar-fix.mp4"
        let message = try #require(wire.message(object(text, author: ChiefIdentity.standard.chiefID), peerReadSeq: 0))
        #expect(message.text == text)
        #expect(message.attachments.isEmpty)
    }

    @Test func myOwnTextIsNeverTurnedIntoAVideo() throws {
        let wire = ChiefWire(identity: .standard)
        let movie = ChiefMacMovie(url: URL(fileURLWithPath: "/var/tmp/x.mp4"), byteCount: 1, duration: 1)
        let message = try #require(wire.message(object("/tmp/x.mp4", author: ChiefIdentity.standard.meID), peerReadSeq: 0,
                                                movies: ["/tmp/x.mp4": movie]))
        #expect(message.text == "/tmp/x.mp4")
        #expect(message.attachments.isEmpty)
    }
}
