import Foundation
import Testing
@testable import CmuxNextDaemon

struct SetCellPixelsRequestWireTests {
    private func line(_ request: some DaemonRequest) throws -> String {
        String(decoding: try WireCoding.encodeRequest(request, id: 7), as: UTF8.self)
    }

    @Test func setCellPixelsWireEncoding() throws {
        #expect(try line(SetCellPixelsRequest(widthPx: 16, heightPx: 32))
            == #"{"cmd":"set-cell-pixels","height_px":32,"id":7,"width_px":16}"#)
        #expect(SetCellPixelsRequest.requiredCapability == nil)
    }

    @Test func setCellPixelsAcceptsDaemonResizeAckPayload() throws {
        let payload = Data(#"{"resizes":[{"surface":1,"cols":201,"rows":49,"reservation_id":1}],"failures":[]}"#.utf8)
        let response = try JSONDecoder().decode(SetCellPixelsRequest.Response.self, from: payload)
        #expect(response == EmptyResponse())
    }

    @Test func terminalCellPixelsClampsNonPositiveDimensions() {
        let clamped = TerminalCellPixels(widthPx: 0, heightPx: -4)
        #expect(clamped == TerminalCellPixels(widthPx: 1, heightPx: 1))

        let retina = TerminalCellPixels(widthPx: 16, heightPx: 32)
        #expect(retina.widthPx == 16)
        #expect(retina.heightPx == 32)
    }
}
