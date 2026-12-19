import AppKit

extension PhoneTabView {
    /// Streams a wired iPhone's screen while the tab is visible (``IPhoneScreenStream``). True once frames come; until
    /// then, and whenever the stream cannot run, false so still frames load (touches go through the driver either way).
    func startIPhoneStream(_ device: PhoneDevice) -> Bool {
        guard device.transport == "usb", screen.isOnScreen, let makeSource = service.iPhoneCapture else { return false }
        if iPhoneStream?.udid != device.id.raw {
            iPhoneStream?.unwanted()
            let stream = IPhoneScreenStream(udid: device.id.raw, deviceName: device.name, source: makeSource())
            stream.onFrame = { [weak self] surface in self?.screen.show(surface: surface) }
            stream.onLive = { [weak self] in self?.streamWentLive() }
            stream.onStills = { [weak self] _ in
                // Hidden or closed: nothing to load. Shown: the next still frame replaces the stream's last one.
                guard let self, !self.closed, self.screen.isOnScreen else { return }
                self.reloadFrame()
            }
            iPhoneStream = stream
        }
        guard let stream = iPhoneStream else { return false }
        stream.want()
        return stream.isLive
    }
}
