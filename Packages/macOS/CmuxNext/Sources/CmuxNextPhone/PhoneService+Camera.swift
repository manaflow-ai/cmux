public import Foundation

/// The live screen's Camera grant on the phone service: read with the Bluetooth status, never asked for except by the
/// person's own Allow Camera (`phone.allowCamera` from Settings › iPhone Use or the palette).
extension PhoneService {
    /// Reads the helper's Camera grant (never asks). A read while the person's Allow Camera waits on macOS's dialog
    /// keeps the row waiting until the dialog is answered.
    func readCamera() async {
        guard let liveCapture else { return setCamera(nil) }
        guard let access = await liveCapture.camera() else { return setCamera(nil) }
        let asking = (camera?.asking ?? false) && access == .notDetermined
        setCamera(IPhoneCameraStatus(access: access, asking: asking))
    }

    /// The person pressed the Camera row's button: Allow Camera asks macOS once (its dialog, through the helper), Open
    /// Camera Settings opens System Settings › Privacy & Security › Camera (`open`), since macOS never asks again once
    /// Camera was turned off. Any other state just reads the grant again. Returns the helper call it started, if any.
    @discardableResult
    public func allowCamera(open: @MainActor (URL) -> Void) -> Task<Void, Never>? {
        guard let liveCapture else { return nil }
        switch camera?.button {
        case .openSettings?:
            if let url = IPhoneCameraStatus.settingsURL { open(url) }
            return nil
        case .allow?:
            setCamera(IPhoneCameraStatus(access: .notDetermined, asking: true))
            // task-owner: one helper call; the helper bounds its wait for the person's answer under the daemon's 20 s.
            return Task { [weak self] in
                let (access, answered) = await liveCapture.requestCamera()
                guard let self else { return }
                setCamera(access.map { IPhoneCameraStatus(access: $0, asking: !answered && $0 == .notDetermined) })
            }
        case nil:
            // task-owner: one read-only helper call.
            return Task { [weak self] in await self?.readCamera() }
        }
    }

    private func setCamera(_ status: IPhoneCameraStatus?) {
        if status != camera { camera = status }
    }
}
