import AppKit

/// A wired real iPhone's live screen in the phone tab (``IPhoneLiveStream``): video over the still frame while the
/// tab shows the phone. Still frames keep loading under it, and touches keep going through them, so the tab works the
/// same when the capture is refused (no helper, an older one, no Camera grant) or ends (the phone was unplugged).
extension PhoneTabView {
    /// Starts streaming `device` unless it streams already. Only a real iPhone, only while the screen is on screen.
    func startIPhoneStream(_ device: PhoneDevice) {
        guard device.mode == .device, screen.isOnScreen, service.liveCapture != nil else { return }
        if iPhoneStream?.id == device.id { return }
        stopIPhoneStream()
        let slot = IPhoneStreamSlot(id: device.id)
        iPhoneStream = slot
        let id = device.id
        // task-owner: asks the helper once where the phone's frames stream; ends with its answer, and starts nothing
        // when the tab stopped or moved to another phone meanwhile (the slot is no longer this one).
        Task { [weak self] in
            guard let self, let watch = try? await service.liveIPhoneWatch(id), iPhoneStream === slot else { return }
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

    init(id: PhoneDeviceID) {
        self.id = id
    }
}
