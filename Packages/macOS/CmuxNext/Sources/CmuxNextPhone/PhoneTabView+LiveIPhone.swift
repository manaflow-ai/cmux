import AppKit

/// A wired real iPhone's live screen in the phone tab (``IPhoneLiveStream``): video over the still frame while the
/// tab shows the phone. Still frames keep loading under it, and touches keep going through them, so the tab works the
/// same when the capture is refused (no helper, an older one, no Camera grant) or ends (the phone was unplugged).
extension PhoneTabView {
    /// Starts streaming `device` unless it streams already. Only a real iPhone, only while the screen is on screen.
    func startIPhoneStream(_ device: PhoneDevice) {
        guard device.mode == .device, screen.isOnScreen, service.liveCapture != nil else { return }
        if let slot = iPhoneStream, slot.id == device.id, !slot.mayRetry(camera: service.camera) { return }
        stopIPhoneStream()
        let slot = IPhoneStreamSlot(id: device.id, camera: service.camera)
        iPhoneStream = slot
        let id = device.id
        // task-owner: asks the helper once where the phone's frames stream; ends with its answer, and starts nothing
        // when the tab stopped or moved to another phone meanwhile (the slot is no longer this one). A refusal (no
        // Camera grant yet) is kept with the grant it met, so the tab asks again once that changes (the person
        // allowed Camera) instead of keeping stills until it is reopened.
        Task { [weak self] in
            guard let self else { return }
            let watch = try? await service.liveIPhoneWatch(id)
            guard iPhoneStream === slot else { return }
            guard let watch else {
                slot.refused = true
                return
            }
            let stream = IPhoneLiveStream(port: watch.port, secret: watch.secret)
            stream.onSample = { [weak self] sample in self?.screen.show(sample: sample) }
            stream.onEnd = { [weak self] in
                guard let self, iPhoneStream === slot else { return }
                iPhoneStream = nil
                screen.endVideo()
            }
            slot.stream = stream
            stream.start()
        }
    }

    /// Closes the phone's stream (the helper stops its capture once nothing else uses it); the still frame shows.
    func stopIPhoneStream() {
        guard let slot = iPhoneStream else { return }
        iPhoneStream = nil
        slot.stream?.stop()
        screen.endVideo()
    }
}

/// The real iPhone a tab streams, and its stream once the helper said where it is.
@MainActor
final class IPhoneStreamSlot {
    let id: PhoneDeviceID
    var stream: IPhoneLiveStream?
    /// The helper refused the stream (no Camera grant, no capture device yet).
    var refused = false
    /// The Camera grant when the stream was asked for.
    let camera: IPhoneCameraStatus?

    init(id: PhoneDeviceID, camera: IPhoneCameraStatus?) {
        self.id = id
        self.camera = camera
    }

    /// Whether the tab asks the helper again: only after a refusal, and only once the Camera grant changed since,
    /// so a still frame's reload never asks again under the grant that was just refused.
    func mayRetry(camera now: IPhoneCameraStatus?) -> Bool {
        refused && now != camera
    }
}
