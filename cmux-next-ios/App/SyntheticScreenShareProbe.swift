#if DEBUG
import CmuxMobileBrowserStream
import UIKit

/// `CMUX_SCREEN_SHARE_SYNTHETIC=1`: runs the synthetic screen-share detector in the app's own
/// window scene, where the decoder's layer is composited and the renderer's displayed pixels can
/// be read (the kit test host has no scene: SyntheticScreenSharingTests). 20 frames at 320x240
/// and at 1280x720; each must show its grey, p95 under 250 ms. The verdict goes on
/// `debug.screenShareSyntheticSummary` ("PASS ..." or "FAIL ...") for SyntheticScreenSharingUITests.
@MainActor
enum SyntheticScreenShareProbe {
    static let identifier = "debug.screenShareSyntheticSummary"

    static func startIfRequested() {
        guard ProcessInfo.processInfo.environment["CMUX_SCREEN_SHARE_SYNTHETIC"] == "1" else { return }
        Task { @MainActor in
            let window = await keyWindow()
            let host = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
            host.isUserInteractionEnabled = false
            window.addSubview(host)
            var lines: [String] = []
            var passed = true
            for (width, height) in [(Int32(320), Int32(240)), (1280, 720)] {
                let result = await SyntheticScreenShare.run(width: width, height: height, presentingIn: host)
                print(result.line)
                lines.append(result.line)
                passed = passed && result.passed
            }
            host.removeFromSuperview()
            publish((passed ? "PASS " : "FAIL ") + lines.joined(separator: " | "), in: window)
        }
    }

    private static func keyWindow() async -> UIWindow {
        while true {
            if let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })?
                .windows.first(where: \.isKeyWindow) {
                return window
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func publish(_ line: String, in window: UIWindow) {
        let probe = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        probe.isAccessibilityElement = true
        probe.accessibilityTraits = .staticText
        probe.accessibilityIdentifier = identifier
        probe.accessibilityLabel = line
        probe.accessibilityValue = line
        // A presented sheet owns its accessibility tree: put the probe in the front controller.
        var controller = window.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        (controller?.view ?? window).addSubview(probe)
    }
}
#endif
