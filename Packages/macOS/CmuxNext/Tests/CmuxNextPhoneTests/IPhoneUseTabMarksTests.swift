import AppKit
import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextPhone

/// What the phone tab shows while an agent drives a phone, as a fleet capture of the `iphone-use` build found it
/// (2026-12-11): the banner's text, the touch ring, and a phone shut down under an open tab.
@MainActor
@Suite struct IPhoneUseTabMarksTests {
    /// The banner showed only its icon and Stop: its label had low compression resistance under a width cap and
    /// the stack view squeezed it to nothing.
    @Test func theBannerShowsItsText() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        let banner = PhoneAgentBanner()
        let view = banner.view
        view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: host.topAnchor, constant: 8),
            view.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            view.widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, constant: -48),
        ])
        for shown in [PhoneAgentBanner.Shown.driving(agent: "Claude"), .stopped] {
            banner.show(shown)
            host.layoutSubtreeIfNeeded()
            #expect(banner.label.frame.width >= banner.label.intrinsicContentSize.width - 1, "\(shown): the text is cut")
        }
    }

    /// No ring ever showed: the layer's opacity went to 0 in the same pass it was added. The ring now fades out
    /// by an explicit animation from full strength.
    @Test func anAgentTouchDrawsARingThatFades() {
        let view = PhoneScreenView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        view.wantsLayer = true
        view.show(image: NSImage(size: NSSize(width: 100, height: 200)))
        view.layoutSubtreeIfNeeded()
        view.ripple(at: CGPoint(x: 0.5, y: 0.5))
        let ring = view.touchMarks.first
        #expect(ring != nil)
        let fade = ring?.animation(forKey: "fade") as? CABasicAnimation
        #expect(fade?.fromValue as? Double == 1 && fade?.toValue as? Double == 0)
        #expect(fade?.duration == PhoneScreenView.rippleSeconds)
    }

    /// A simulator shut down outside cmux kept its tab's last frame and live buttons: a call that finds it not
    /// running now lists phones again, so the tab offers Boot.
    @Test func aCallOnAShutDownPhoneRelistsSoItsTabOffersBoot() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("simctl-list")))
        runner.answer(["devicectl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("devicectl-list")))
        let backend = XcodePhoneBackend(runner: runner, hid: ShutDownHID())
        let phones = PhoneService(backend: backend, recorder: PhoneRecorder(backend: backend, root: temporaryFolder(), makeID: { "rec" }),
                                  scratch: temporaryFolder())
        let phone = try await phones.defaultDevice()
        let lists = runner.runs.filter { $0.contains("list") }.count
        let before = phones.changeCount
        await #expect(throws: PhoneError.self) { try await phones.send(.tap(PhonePoint(x: 10, y: 10)), to: phone.id) }
        #expect(runner.runs.filter { $0.contains("list") }.count > lists, "lists phones again")
        #expect(phones.changeCount > before, "tabs refresh")
    }
}

/// A simulator HID path whose simulator has shut down.
private final class ShutDownHID: SimulatorHIDSending {
    func screenSize(of udid: String) async throws -> CGSize { throw PhoneError.notRunning("sim:\(udid)") }
    func send(touches: [PhoneTouch], to udid: String) async throws { throw PhoneError.notRunning("sim:\(udid)") }
    func send(keys: [PhoneKeyStroke], to udid: String) async throws { throw PhoneError.notRunning("sim:\(udid)") }
    func press(page: UInt32, usage: UInt32, on udid: String) async throws { throw PhoneError.notRunning("sim:\(udid)") }
    func toggleSoftwareKeyboard(on udid: String) async throws { throw PhoneError.notRunning("sim:\(udid)") }
}
