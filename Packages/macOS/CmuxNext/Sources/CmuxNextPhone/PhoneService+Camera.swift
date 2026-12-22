public import Foundation

/// The live screen's Camera grant on the phone service: read with the Bluetooth status, asked for by the person's own
/// Allow Camera (`phone.allowCamera` from Settings › iPhone Use or the palette) and by an agent's first iPhone Use action
/// (``askCameraForAgent()``). macOS's dialog is always the person's to answer.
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

    /// An agent is about to use iPhone Use: while Camera was never answered, macOS asks now (its dialog, through the
    /// helper) and the action waits for the answer, so the phone pane shows the live screen instead of stills from the
    /// first action on. The live screen is essential to iPhone Use (Aziz, 2026-12-21: "let agents make the prompt come up
    /// when they attempt to use iPhone Use. it should be treated as essential."). Nothing here answers the dialog. A grant
    /// already answered (allowed, turned off, blocked) or a dialog still open asks nothing; actions during one ask wait
    /// on it, and an answer of Don't Allow lets the agent go on with stills.
    public func askCameraForAgent() async {
        if let running = cameraAsk { return await running.value }
        guard let liveCapture else { return }
        if let camera, camera.access != .notDetermined || camera.asking { return }
        // task-owner: one read and at most one helper ask; the helper bounds its wait for the answer under the daemon's 20 s.
        let ask = Task { [weak self] in
            guard let self else { return }
            if camera == nil { await readCamera() }
            guard camera?.access == .notDetermined, camera?.asking != true else { return }
            setCamera(IPhoneCameraStatus(access: .notDetermined, asking: true))
            let (access, answered) = await liveCapture.requestCamera()
            setCamera(access.map { IPhoneCameraStatus(access: $0, asking: !answered && $0 == .notDetermined) })
        }
        cameraAsk = ask
        await ask.value
        cameraAsk = nil
    }

    private func setCamera(_ status: IPhoneCameraStatus?) {
        if status != camera { camera = status }
    }
}
