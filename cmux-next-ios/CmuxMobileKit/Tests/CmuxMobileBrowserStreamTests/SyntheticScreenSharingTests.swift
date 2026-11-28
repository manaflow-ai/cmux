#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileBrowserStream

/// The decode half of the synthetic screen-share detector: synthetic host H.264 through the real
/// sink and VideoToolbox decoder, every frame in order at its size.
///
/// No pixel readback here, on purpose. `displayedPixelBuffer()` needs the layer composited in a
/// window scene, and the SwiftPM test host has no UIWindowScene (`connectedScenes` is empty), so
/// that half could never pass in this target (cmux#63092 at cebabaaa0936: "window scene: false,
/// displayed: none"). The app runs the full check, displayed grey pixels and p95 included:
/// `SyntheticScreenShareProbe` with CMUX_SCREEN_SHARE_SYNTHETIC=1, read by
/// `SyntheticScreenSharingUITests` (cmux-next-ios/FlowSuite/SYNTHETIC-SCREEN-SHARING.md).
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct SyntheticScreenSharingTests {
    @Test(arguments: [320, 1280])
    func hostFramesDecodeInOrder(width: Int32) async throws {
        let height: Int32 = width == 320 ? 240 : 720
        let result = await SyntheticScreenShare.run(width: width, height: height, presentingIn: nil)
        print(result.line)
        #expect(result.failure == nil, "\(result.line)")
        #expect(result.received == SyntheticScreenShare.frameCount)
        #expect(result.decoded == SyntheticScreenShare.frameCount)
    }
}
#endif
