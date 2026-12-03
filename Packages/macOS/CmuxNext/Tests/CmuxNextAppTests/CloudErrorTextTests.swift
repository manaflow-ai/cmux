@testable import CmuxNextApp
@testable import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDaemonService
import CmuxNextDesign
import Foundation
import Testing

/// A Cloud failure reads as what failed and the next step, never a Swift
/// dump. The `/api/vm` error body's `action` ("Run `…`") and `traceId`
/// (`web/services/vms/routeHelpers.ts` `vmErrorResponse`) reach the person;
/// before, `CloudAPIError.from` kept only the message.
@MainActor
struct CloudErrorTextTests {
    static func body(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    @Test func theServerActionAndTraceIDFollowTheMessage() {
        let error = CloudAPIError.from(status: 409, data: Self.body([
            "error": "vm_resize_in_progress", "message": "raw", "action": "Wait for the current resize to finish, then retry.",
            "traceId": "abc123", "ui": ["message": "Cloud VM vm-1 is already resizing.", "traceId": "abc123"],
        ]), headerCode: nil)
        #expect(error == .http(status: 409, code: "vm_resize_in_progress", message: "Cloud VM vm-1 is already resizing.",
                               action: "Wait for the current resize to finish, then retry.", traceId: "abc123"))
        #expect(error.description == "Cloud VM vm-1 is already resizing. Wait for the current resize to finish, then retry. (trace abc123)")
        #expect(CloudStrings.errorText(error)
            == "Cloud VM vm-1 is already resizing. Wait for the current resize to finish, then retry. \(CloudStrings.trace("abc123"))")
    }

    /// The server's own actions (`routeHelpers.ts`) written for an API
    /// caller or the classic `cmux vm` CLI: the app shows the message and
    /// trace id without them; the log (`description`) keeps them.
    @Test(arguments: [
        ("vm_not_found", "Run `cmux vm ls` to see available Cloud VMs. If the VM stopped while idle, start a new one with `cmux vm new`."),
        ("vm_access_requires_pro", "Upgrade to Pro at https://cmux.com/pricing to reconnect vm-1, or delete it with `cmux vm rm vm-1`."),
        ("vm_active_limit_exceeded", "Upgrade to cmux Pro at https://cmux.com/pricing for more active machines, or free a slot with `cmux vm rm <id>`."),
        ("vm_network_full", "Delete machines you no longer use with `cmux vm rm <id>`, or revoke Macs you no longer use on the network."),
        ("vm_image_unavailable", "A different machine kind (for example `cmux vm new --base`) may still be available."),
        ("vm_cloud_service_unavailable", "Retry once. If it fails again, run `cmux vm ls` to check whether a VM was created."),
        ("vm_attach_transport_unsupported", "Request the attach endpoint with transport \"cmux-remote\" (supported: cmux-remote), or update cmux."),
    ])
    func anActionForAnAPICallerIsNotShown(code: String, action: String) {
        let error = CloudAPIError.from(status: 409, data: Self.body(["error": code, "message": "It failed.", "action": action, "traceId": "t-1"]),
                                       headerCode: code)
        #expect(error.description == "It failed. \(action) (trace t-1)")
        #expect(CloudStrings.errorText(error) == "It failed. \(CloudStrings.trace("t-1"))")
    }

    /// Leo's NIGHTLY 2026-12-01: a machine stuck starting read "Couldn't reach cmux Cloud. Check your network" while the
    /// network was fine. A machine operation with no answer names the machine; only a request that failed to connect
    /// blames the network.
    @Test func aMachineThatNeverAnsweredIsNotANetworkFailure() {
        let text = CloudStrings.errorText(CloudAPIError.timedOut(CloudDaemon.machineNotAnswering))
        #expect(text.contains("may still be starting"))
        #expect(!text.contains("network"))
        #expect(CloudStrings.errorText(CloudAPIError.transport("connection refused")) == CloudStrings.apiUnreachable)
    }

    /// A CLI or probe caller reads why a Cloud call never connected; a person still reads only the plain sentence.
    @Test func aCallerReadsTheTransportCause() {
        let error = CloudAPIError.transport("the cmux API did not answer: error sending request: dns error")
        #expect(CloudStrings.errorText(error) == CloudStrings.apiUnreachable)
        #expect(error.callerCause == "the cmux API did not answer: error sending request: dns error")
        #expect(CloudAPIError.timedOut("cloud.x").callerCause == nil)
        #expect(CloudAPIError.transport("").callerCause == nil)
    }

    /// The app server's refusal at the team's machine count limit says so, not "Something went wrong": a person
    /// who reads it can delete a machine and start the chat (cmux#40159, the dev team at 18 of 18).
    @Test func aCreateAtTheMachineLimitSaysSo() {
        let refusal = CloudAppOpFailure(code: "cmux.cloud.vm_limit", message: "cloud.quota.vm_limit")
        #expect(CloudStrings.errorText(refusal) == CloudMoveStrings.machineLimit)
        #expect(CloudStrings.errorText(refusal) != PlainErrorText.generic)
        #expect(CloudStrings.errorText(CloudAppOpFailure(code: "cmux.cloud.other", message: "x")) == PlainErrorText.generic)
    }

    /// A Cloud request the app server refused as sent too often says to wait, not "Something went wrong" (cmux#45774).
    @Test func aRateLimitedRefusalSaysToWait() {
        let refusal = CloudAppOpFailure(code: "cmux.cloud.rate_limited", message: "cloud.rate_limited")
        #expect(CloudStrings.errorText(refusal) != PlainErrorText.generic)
        #expect(CloudStrings.errorText(refusal).contains("Wait a minute"))
    }

    @Test func aFailedCreationReadsAsTheErrorText() {
        let creation = CloudMachineCreation(windowID: nil)
        creation.fail(CloudAPIError.timedOut("POST /api/vm"))
        #expect(creation.phase == .failed(CloudStrings.apiTimedOut))
    }

    /// An action for a person stays, a checkout link under /api/billing included.
    @Test func anActionForAPersonIsShown() {
        let action = "Get more Cloud VM credits at https://cmux.com/api/billing/checkout?plan=pro, or ask a team admin to add some, then retry."
        let error = CloudAPIError.http(status: 402, code: "vm_create_credits_required", message: "Out of credits.", action: action, traceId: nil)
        #expect(CloudStrings.errorText(error) == "Out of credits. \(action)")
    }

    @Test func aBodyWithoutActionOrTraceReadsAsBefore() {
        let error = CloudAPIError.from(status: 409, data: Self.body(["error": "busy", "message": "Resize in progress.", "action": "  "]),
                                       headerCode: "vm_resize_in_progress")
        #expect(error == .http(status: 409, code: "vm_resize_in_progress", message: "Resize in progress."))
        #expect(error.description == "Resize in progress.")
        #expect(CloudAPIError.from(status: 502, data: Data("<html>".utf8), headerCode: nil).description == "HTTP 502")
    }

    @Test func theUITraceIDIsKeptWhenTheTopLevelOneIsMissing() {
        let error = CloudAPIError.from(status: 500, data: Self.body(["error": "internal", "ui": ["message": "Try again.", "traceId": "t-9"]]),
                                       headerCode: nil)
        #expect(error.text(trace: { "[\($0)]" }) == "Try again. [t-9]")
    }

    @Test func theOtherAPIFailuresSayWhatToDoWithoutAnAPIPath() {
        #expect(CloudStrings.errorText(CloudAPIError.notSignedIn) == CloudStrings.signInFirst)
        #expect(CloudStrings.errorText(CloudAPIError.noBackend(URL(string: "http://127.0.0.1:1")!)) == CloudStrings.localBackend)
        #expect(CloudStrings.errorText(CloudAPIError.timedOut("/api/vm")) == CloudStrings.apiTimedOut)
        #expect(!CloudStrings.apiTimedOut.contains("/api/"))
        #expect(CloudStrings.errorText(CloudAPIError.transport("The Internet connection appears to be offline.")) == CloudStrings.apiUnreachable)
        #expect(!CloudStrings.apiUnreachable.contains("offline."), "the system's network text reached the toast")
        #expect(CloudStrings.errorText(CloudAPIError.decoding("keyNotFound(…)")) == CloudStrings.apiUnreadable)
    }

    @Test func theApprovalsRouteKeepsTheServerActionAndTrace() {
        let error = CloudAPIError.http(status: 409, code: "vm_other", message: "Busy.", action: "Retry in a minute.", traceId: "t1")
        #expect(CloudStrings.approvalsFailure(error, text: CloudStrings.apiErrorText) == .failed("Busy. Retry in a minute. \(CloudStrings.trace("t1"))"))
        #expect(CloudStrings.approvalsFailure(.decoding("keyNotFound(…)"), text: CloudStrings.apiErrorText) == .failed(CloudStrings.apiUnreadable))
    }

    private struct Opaque: Error {}

    /// A system error reads in plain words, any other as one plain generic line: never Cocoa's
    /// "Error Domain=… Code=…" or a Swift dump (Leo, 2026-11-12: "we want good error states. We
    /// don't want busted errors.").
    @Test func aSystemOrUnknownErrorReadsInPlainWords() {
        #expect(CloudStrings.errorText(URLError(.notConnectedToInternet)) == PlainErrorText.words(.offline))
        #expect(CloudStrings.errorText(POSIXError(.ENOSPC)) == PlainErrorText.words(.noSpace))
        #expect(CloudStrings.errorText(Opaque()) == PlainErrorText.generic)
        #expect(CloudStrings.errorText(NSError(domain: "x", code: -1)) == PlainErrorText.generic)
        #expect(CloudStrings.errorText(NSError(domain: NSCocoaErrorDomain, code: 4)) == PlainErrorText.words(.notFound))
        let errors: [any Error] = [URLError(.badServerResponse), CocoaError(.fileWriteUnknown), Opaque(),
                                   NSError(domain: "x", code: -1), CloudAPIError.transport("Error Domain=NSURLErrorDomain Code=-1009")]
        for error in errors {
            let text = CloudStrings.errorText(error)
            #expect(!text.contains("Error Domain=") && !text.contains("Code=") && !text.contains("Opaque"), "\(text)")
        }
    }

    /// No Cloud failure toast tells a person to run a CLI command; Retry on the toast is the way on.
    @Test func noFailureNamesTheDiagnosticsCommand() {
        for text in [CloudStrings.apiTimedOut, CloudStrings.apiUnreachable, CloudMoveStrings.moveFailed("x"),
                     CloudBringBackStrings.failed("x"), CloudStrings.linkCheckFailed] {
            #expect(!text.contains("cmux cloud diagnostics"), "\(text)")
        }
    }

    /// A machine that never came to the relay names no code: "didn't connect: relay" told a person nothing to do.
    @Test func aMachineThatNeverCameOnlineNamesNoCode() {
        #expect(CloudMoveStrings.notConnected("dev", because: "relay") == CloudMoveStrings.notConnected("dev"))
        #expect(CloudMoveStrings.notConnected("dev", because: "its sign-in expired").contains("its sign-in expired"))
    }

    @Test func anActionFailureReadsAsItsMessage() {
        #expect(CloudStrings.errorText(ActionFailure(message: "No Cloud machine is selected.")) == "No Cloud machine is selected.")
    }

    /// A create's failure reads as the ensure's or the CLI's own sentence, not "Something went wrong."
    /// (start-matrix environment and repo rows, 2026-11-24).
    @Test func aCreateFailureReadsAsItsOwnSentence() {
        #expect(CloudStrings.errorText(CloudAppOpFailure(code: "cmux.cloud.environment_not_found", message: "No environment named web.")) == "No environment named web.")
        #expect(CloudStrings.errorText(CloudAppOpFailure(code: "cmux.cloud.bad_response", message: "")) == "cmux.cloud.bad_response")
        let refused = "backend capability refused: machine_create.bootstrap (backend https://cloud-api.cmux.dev)"
        #expect(CloudStrings.errorText(CloudEnvironmentBootstrap.CreateRefused(stderr: Data((refused + "\n").utf8))) == refused)
        #expect(CloudStrings.errorText(CloudEnvironmentBootstrap.CreateRefused(stderr: Data())) != PlainErrorText.generic)
    }
}
