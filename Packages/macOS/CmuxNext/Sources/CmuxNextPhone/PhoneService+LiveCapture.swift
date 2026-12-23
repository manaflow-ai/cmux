import Foundation

extension PhoneService {
    /// Where a wired real iPhone's live frames stream (``IPhoneLiveCapture/watch``), for the phone pane. Only the cable
    /// is needed, so it does not depend on the connection that drives input. Throws when there is no capture (no
    /// helper, not a real iPhone) or the helper refused; the pane keeps its still frames then.
    func liveIPhoneWatch(_ id: PhoneDeviceID) async throws -> IPhoneLiveCapture.Watch {
        guard id.mode == .device, let liveCapture else { throw PhoneError.unsupported(mode: id.mode, what: "live screen") }
        // The screen in points lets the helper check the capture device is this phone's (its name is the other half).
        let points = try? await backend.screenPoints(id)
        return try await liveCapture.watch(id.raw, points: points)
    }
}
