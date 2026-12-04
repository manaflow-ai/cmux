import Foundation
import Testing
@testable import CmuxNextBrowser

/// "Can't share your screen: Something went wrong" on Google Meet in a Chromium tab (#66672): the
/// prompt bar's Allow granted getDisplayMedia, but Chromium captures in cmux's own process and
/// macOS kept Screen Recording off for cmux, so ScreenCaptureKit failed and nothing asked macOS
/// or said where to turn it on. The gate asks macOS first and tells the person in the prompt bar.
@MainActor @Suite struct BrowserSystemCaptureGateTests {
    @MainActor final class FakeAccess: BrowserSystemCaptureAccess {
        var statuses: [BrowserSystemCapture: BrowserSystemCaptureStatus]
        var grantsOnRequest: Set<BrowserSystemCapture> = []
        var requested: [BrowserSystemCapture] = []
        var opened: [BrowserSystemCapture] = []

        init(_ statuses: [BrowserSystemCapture: BrowserSystemCaptureStatus]) { self.statuses = statuses }

        func status(_ capture: BrowserSystemCapture) -> BrowserSystemCaptureStatus { statuses[capture] ?? .notDetermined }
        func requestScreenRecording() -> Bool {
            requested.append(.screenRecording)
            return grantsOnRequest.contains(.screenRecording)
        }
        func requestDevice(_ capture: BrowserSystemCapture) async -> Bool {
            requested.append(capture)
            let granted = grantsOnRequest.contains(capture)
            statuses[capture] = granted ? .granted : .denied
            return granted
        }
        func openSettings(_ capture: BrowserSystemCapture) { opened.append(capture) }
    }

    /// The tab's prompt bar, as the gate sees it.
    @MainActor final class Bar {
        var prompts: [BrowserPrompt] = []
        var notify: BrowserSystemCaptureGate.Notify {
            { [self] kind, answer in prompts.append(BrowserPrompt(kind: kind, origin: "https://meet.google.com", completion: answer)) }
        }
    }

    @Test func screenRecordingOnSharesWithoutAsking() {
        let access = FakeAccess([.screenRecording: .granted])
        let bar = Bar()
        #expect(BrowserSystemCaptureGate(access: access).allowsScreenShare(pending: bar.prompts, notify: bar.notify))
        #expect(access.requested.isEmpty)
        #expect(bar.prompts.isEmpty)
    }

    /// The reported bug: Screen Recording off. macOS is asked (its alert, the first time), the page
    /// is refused rather than granted into a capture that cannot start, and the bar names the list
    /// in System Settings and opens it.
    @Test func screenRecordingOffAsksMacOSAndSaysWhereToTurnItOn() throws {
        let access = FakeAccess([.screenRecording: .notDetermined])
        let bar = Bar()
        #expect(!BrowserSystemCaptureGate(access: access).allowsScreenShare(pending: bar.prompts, notify: bar.notify))
        #expect(access.requested == [.screenRecording])
        let notice = try #require(bar.prompts.first)
        #expect(notice.kind == .systemCaptureOff(.screenRecording))
        notice.respond(.accept)
        #expect(access.opened == [.screenRecording])
    }

    @Test func notNowOpensNothing() throws {
        let access = FakeAccess([.screenRecording: .denied])
        let bar = Bar()
        _ = BrowserSystemCaptureGate(access: access).allowsScreenShare(pending: bar.prompts, notify: bar.notify)
        try #require(bar.prompts.first).respond(.cancel)
        #expect(access.opened.isEmpty)
    }

    /// macOS's alert granted it at once (a grant macOS already held for another reason).
    @Test func aGrantFromTheRequestShares() {
        let access = FakeAccess([.screenRecording: .notDetermined])
        access.grantsOnRequest = [.screenRecording]
        let bar = Bar()
        #expect(BrowserSystemCaptureGate(access: access).allowsScreenShare(pending: bar.prompts, notify: bar.notify))
        #expect(bar.prompts.isEmpty)
    }

    /// Meet retries getDisplayMedia: one notice stays, never a stack of them.
    @Test func aPageThatAsksAgainGetsOneNotice() {
        let access = FakeAccess([.screenRecording: .denied])
        let bar = Bar()
        let gate = BrowserSystemCaptureGate(access: access)
        _ = gate.allowsScreenShare(pending: bar.prompts, notify: bar.notify)
        _ = gate.allowsScreenShare(pending: bar.prompts, notify: bar.notify)
        #expect(bar.prompts.count == 1)
    }

    /// Camera never asked by macOS: its alert comes first, then the engine opens the device.
    @Test func cameraNeverAskedAsksMacOSThenProceeds() async {
        let access = FakeAccess([.camera: .notDetermined])
        access.grantsOnRequest = [.camera]
        let bar = Bar()
        await withCheckedContinuation { done in
            BrowserSystemCaptureGate(access: access).prepareDevices(for: .camera, pending: { bar.prompts }, notify: bar.notify) {
                done.resume()
            }
        }
        #expect(access.requested == [.camera])
        #expect(bar.prompts.isEmpty)
    }

    /// The person clicks Don't Allow in macOS's own camera alert: no second notice on top of it.
    @Test func aRefusalInMacOSsAlertAddsNoNotice() async {
        let access = FakeAccess([.camera: .notDetermined])
        let bar = Bar()
        await withCheckedContinuation { done in
            BrowserSystemCaptureGate(access: access).prepareDevices(for: .camera, pending: { bar.prompts }, notify: bar.notify) {
                done.resume()
            }
        }
        #expect(access.requested == [.camera])
        #expect(bar.prompts.isEmpty)
    }

    /// Microphone off in macOS: the bar says so and opens Privacy_Microphone; the page's answer
    /// still goes through (a Chromium Deny would block the site after the macOS fix).
    @Test func microphoneOffSaysSoAndStillProceeds() async throws {
        let access = FakeAccess([.camera: .granted, .microphone: .denied])
        let bar = Bar()
        await withCheckedContinuation { done in
            BrowserSystemCaptureGate(access: access).prepareDevices(for: .cameraAndMicrophone, pending: { bar.prompts }, notify: bar.notify) {
                done.resume()
            }
        }
        #expect(access.requested.isEmpty)
        #expect(bar.prompts.map(\.kind) == [.systemCaptureOff(.microphone)])
        try #require(bar.prompts.first).respond(.accept)
        #expect(access.opened == [.microphone])
    }

    @Test func kindsWithoutADeviceProceedAtOnce() {
        let access = FakeAccess([:])
        var proceeded = false
        BrowserSystemCaptureGate(access: access).prepareDevices(for: .location, pending: { [] }, notify: { _, _ in }) { proceeded = true }
        #expect(proceeded)
        #expect(access.requested.isEmpty)
    }

    @Test func eachGrantOpensItsOwnSystemSettingsList() {
        #expect(BrowserSystemCapture.screenRecording.settingsURL?.absoluteString
            == "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        #expect(BrowserSystemCapture.camera.settingsURL?.absoluteString.hasSuffix("?Privacy_Camera") == true)
        #expect(BrowserSystemCapture.microphone.settingsURL?.absoluteString.hasSuffix("?Privacy_Microphone") == true)
        #expect(BrowserSystemCapture.screenRecording.needsRelaunch)
        #expect(!BrowserSystemCapture.camera.needsRelaunch)
        #expect(BrowserSystemCapture.needed(by: .screenShare) == [.screenRecording])
        #expect(BrowserSystemCapture.needed(by: .cameraAndMicrophone) == [.camera, .microphone])
        #expect(BrowserSystemCapture.needed(by: .notifications).isEmpty)
    }

    /// The Screen Recording notice says to reopen cmux: macOS reads the grant once per launch.
    /// (The wording is short for the prompt bar's text budget; the test checks the instruction, not the phrasing.)
    @Test func theNoticeNamesTheListAndTheRelaunch() {
        let screen = Strings.systemCaptureOff(.screenRecording, origin: "https://meet.google.com")
        #expect(screen.contains("Screen & System Audio Recording"))
        #expect(screen.contains("reopen"))
        #expect(!Strings.systemCaptureOff(.camera, origin: "https://meet.google.com").contains("reopen"))
        #expect(BrowserPrompt(kind: .systemCaptureOff(.camera), origin: "", completion: { _ in }).dismissalResponse == .cancel)
    }
}
