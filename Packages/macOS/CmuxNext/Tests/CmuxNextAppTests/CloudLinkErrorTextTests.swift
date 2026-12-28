@testable import CmuxNextApp
@testable import CmuxNextCloud
@testable import CmuxNextCloudUI
import Darwin
import Foundation
import Testing

/// A Cloud link failure reads as what failed and the next step. Before, the
/// app showed "(unsupported)" or "(directory is open to others)" and printed
/// `CloudLinkError` as a Swift dump; now each case has a description and a
/// localized message.
@MainActor
struct CloudLinkErrorTextTests {
    @Test(arguments: [
        CloudLinkError.disconnected(reason: "eof"), .revoked(reason: "gone"), .helperNotRunning(reason: "no"),
        .unsafeSocket("socket has another owner"), .openDirectory(path: "/tmp/a b", parent: false),
        .invalidAnswer("not a carrier"), .notUp(state: "starting"), .failed(code: "cmux.cloud.x", message: ""), .unsupported,
    ])
    func everyLinkErrorHasADescriptionWithANextStep(error: CloudLinkError) {
        #expect(error.localizedDescription == error.description)
        #expect(!error.description.contains("CloudLinkError"), "\(error.description)")
        #expect(error.description.contains("Connect"), "\(error.description)")
        #expect(CloudAppLinks.endedMessage(error).contains("Connect"), "\(CloudAppLinks.endedMessage(error))")
    }

    /// A NEXT Nightly's Cloud chat failed with only "Disconnected from the Cloud machine. Click Connect
    /// to connect again.": the link's reason was dropped here and logged at info, which a shipped build
    /// doesn't keep. The reason now reads in the message (and so in the CLI's failure).
    @Test func aDroppedLinkSaysWhyInItsOwnWords() {
        #expect(CloudAppLinks.endedMessage(CloudLinkError.disconnected(reason: "receiver refused: Authority"))
            == CloudStrings.linkDisconnected(because: "receiver refused: Authority"))
        #expect(CloudAppLinks.endedMessage(CloudLinkError.disconnected(reason: "receiver refused: Authority")).contains("Authority"))
        #expect(CloudAppLinks.endedMessage(CloudLinkError.disconnected(reason: "connection ended.")) == CloudStrings.linkDisconnected(because: "connection ended"))
    }

    @Test(arguments: ["", "  ", "disconnected", "Disconnected.", "down"])
    func aDropWithNoReasonReadsAsBefore(reason: String) {
        #expect(CloudAppLinks.endedMessage(CloudLinkError.disconnected(reason: reason)) == CloudStrings.linkDisconnected)
    }

    @Test func anotherErrorSaysWhatItWas() {
        struct Timeout: LocalizedError { var errorDescription: String? { "the daemon did not answer within 120 s" } }
        struct Opaque: Error {}
        #expect(CloudAppLinks.endedMessage(Timeout()) == CloudStrings.linkDisconnected(because: "the daemon did not answer within 120 s"))
        #expect(CloudAppLinks.endedMessage(Opaque()) == CloudStrings.linkDisconnected)
    }

    /// A failure whose answer carried only the server's code read "Could not connect to the Cloud
    /// machine (cmux.cloud.x)": the code stays in the log, and the sentence keeps its next step.
    @Test func aFailureWithOnlyACodeShowsNoCode() {
        let bare = CloudLinkError.failed(code: "cmux.cloud.x", message: "")
        #expect(CloudAppLinks.endedMessage(bare) == CloudStrings.linkFailedNoDetail)
        #expect(!bare.description.contains("cmux.cloud.x"), "\(bare.description)")
        #expect(bare.description == "Could not connect to the Cloud machine. Click Connect to try again.")
        #expect(CloudLinkError.failureReason(bare) == nil)
        #expect(CloudLinkError.failureReason(CloudLinkError.helperRefused(code: "handshake", message: "")) == nil)
        let worded = CloudLinkError.failed(code: "vm_start_failed", message: "the provider could not start it")
        #expect(CloudAppLinks.endedMessage(worded) == CloudStrings.linkFailed("the provider could not start it"))
    }

    @Test func unsupportedSaysToUpdateCmux() {
        #expect(CloudAppLinks.endedMessage(CloudLinkError.unsupported) == CloudStrings.linkUnsupported)
        #expect(CloudLinkError.unsupported.description.contains("Update cmux"))
    }

    @Test func aFailedCheckShowsNoEnglishDetail() {
        #expect(CloudAppLinks.endedMessage(CloudLinkError.unsafeSocket("socket has another owner")) == CloudStrings.linkCheckFailed)
        #expect(CloudAppLinks.endedMessage(CloudLinkError.invalidAnswer("not a carrier")) == CloudStrings.linkCheckFailed)
        #expect(CloudAppLinks.endedMessage(CloudLinkError.notUp(state: "starting")) == CloudStrings.linkNotReady("starting"))
    }

    @Test func anOpenDirectoryNamesTheQuotedChmodThatFixesIt() {
        #expect(CloudLinkError.chmodFix(path: "/tmp/a b", parent: false) == "chmod 700 '/tmp/a b'")
        #expect(CloudLinkError.chmodFix(path: "/Users/me", parent: true) == "chmod go-w /Users/me")
        #expect(CloudLinkError.shellQuoted("it's") == "'it'\\''s'")
        #expect(CloudAppLinks.endedMessage(CloudLinkError.openDirectory(path: "/tmp/a b", parent: false))
            == CloudStrings.linkOpenDirectory("/tmp/a b", fix: "chmod 700 '/tmp/a b'"))
        #expect(CloudLinkError.openDirectory(path: "/tmp/a b", parent: false).localizedDescription.contains("`chmod 700 '/tmp/a b'`"))
    }

    @Test func theSocketPolicyReportsAnOpenDirectoryWithItsPath() throws {
        let directory = "/private/tmp/cxl-\(UUID().uuidString.prefix(8).lowercased())"
        #expect(mkdir(directory, 0o755) == 0)
        defer { rmdir(directory) }
        #expect(chmod(directory, 0o755) == 0)
        #expect(throws: CloudLinkError.openDirectory(path: directory, parent: false)) {
            try CloudLinkSocketPolicy.check(directory + "/cmux-link-0123456789ab.sock")
        }
    }
}
