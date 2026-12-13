#if canImport(AVFoundation)
import AVFoundation
@testable import CmuxNextCompat
import Testing

/// A Mac with no microphone or camera is never shown macOS's alert for one (an unattended build Mac raised the
/// microphone alert on 2026-11-30); with a device, macOS is asked and its answer passes through.
struct CaptureAccessTests {
    @Test func noDeviceAnswersFalseWithoutAsking() async {
        for type in [AVMediaType.audio, .video] {
            var asked = false
            let granted = await requestCaptureAccess(type, deviceExists: { _ in false }, ask: { _ in
                asked = true
                return true
            })
            #expect(!granted)
            #expect(!asked)
        }
    }

    @Test func aDevicePassesMacOSsAnswerThrough() async {
        for answer in [true, false] {
            var askedFor: AVMediaType?
            let granted = await requestCaptureAccess(.audio, deviceExists: { $0 == .audio }, ask: {
                askedFor = $0
                return answer
            })
            #expect(granted == answer)
            #expect(askedFor == .audio)
        }
    }
}
#endif
