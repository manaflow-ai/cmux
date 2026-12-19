import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileArtifacts

/// The Mac's refusal of a file read carries its reason to the screen that words it (a browser
/// tab's card for a Mac file): a file cmux on the Mac can't read is not "isn't on the Mac anymore".
@Suite struct LinkFileRefusalReasonTests {
    func reason(_ code: String, _ message: String = "") -> ArtifactUnavailable {
        LinkFileArtifactSource.unavailable(LinkError(code: code, message: message), path: "/Users/a/Desktop/proof.html", macName: "Studio")
    }

    @Test func eachRefusalCodeHasItsReason() {
        #expect(reason("not_found").reason == .missing)
        #expect(reason("unreadable", "cmux on this Mac can't read this file").reason == .unreadable)
        #expect(reason("privacy", "macOS protects this folder").reason == .unreadable)
        #expect(reason("forbidden").reason == .unreadable)
        #expect(reason("unknown_service").reason == .macOutdated)
        #expect(reason("io", "disk").reason == .other)
    }

    @Test func anUnreadableFileIsNotCalledGone() {
        let refusal = reason("unreadable", "cmux on this Mac can't read this file")
        #expect(refusal.message == "cmux on this Mac can't read this file")
        #expect(!reason("forbidden").message.contains("anymore"))
    }

    @Test func noLinkIsOffline() async {
        let source = LinkFileArtifactSource(macName: "Studio", baseDirectory: nil) { nil }
        await #expect(throws: ArtifactUnavailable("Connect to Studio to open proof.html.")) {
            _ = try await source.load(TerminalArtifact(reference: "/Users/a/proof.html", kind: .html))
        }
        do {
            _ = try await source.load(TerminalArtifact(reference: "/Users/a/proof.html", kind: .html))
        } catch let error as ArtifactUnavailable {
            #expect(error.reason == .offline)
        } catch {
            Issue.record("unexpected \(error)")
        }
    }
}
