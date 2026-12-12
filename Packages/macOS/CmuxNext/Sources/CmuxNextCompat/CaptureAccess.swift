#if canImport(AVFoundation)
public import AVFoundation

// The one way cmux asks macOS for the camera or the microphone: only when this Mac has such a device.
//
// `AVCaptureDevice.requestAccess(for:)` shows macOS's alert ("A program running within cmux would like to use
// your microphone") whether or not a device exists. A Mac mini has no microphone and no camera, so there the
// alert asks for something that cannot be used, and on an unattended build Mac nobody is there to answer it: a
// probe's NIGHTLY raised the microphone alert on one on 2026-11-30
// (docs/findings/2026-11-30-fleet-mac-microphone-dialog.md). With no device there is nothing to grant, so the
// request answers false without asking, as a refused grant does: the page's capture, the dictation and the
// remote-view share don't start, as they could not on that Mac after an Allow either.
//
// Reading which devices exist asks for nothing. A device plugged in later is found by the next request.
// `scripts/lint-capture-access.py` keeps every other `AVCaptureDevice.requestAccess` call out of the macOS
// sources.

/// Whether this Mac has a capture device for `mediaType` (`.audio`: a microphone, `.video`: a camera).
/// Asks for nothing.
public func captureDeviceExists(for mediaType: AVMediaType) -> Bool {
    AVCaptureDevice.default(for: mediaType) != nil
}

/// Asks macOS for `mediaType` (its alert, the first time) when this Mac has such a device; true when granted.
/// With no device it answers false without asking.
public func requestCaptureAccess(_ mediaType: AVMediaType) async -> Bool {
    await requestCaptureAccess(mediaType, deviceExists: captureDeviceExists(for:),
                               ask: AVCaptureDevice.requestAccess(for:))
}

/// ``requestCaptureAccess(_:)`` with the device check and macOS's request passed in (tests).
func requestCaptureAccess(_ mediaType: AVMediaType, deviceExists: (AVMediaType) -> Bool,
                          ask: (AVMediaType) async -> Bool) async -> Bool {
    guard deviceExists(mediaType) else { return false }
    return await ask(mediaType)
}
#endif
