import Foundation
import CmuxNextWakeups
import CmuxRemoteLayerWire

extension RemoteLayerPaneSession {
    func startShared(_ runtime: RemoteLayerHelperRuntime, source: RemoteLayerHelperSource,
                             once: RemoteLayerHelperSigner?, generation: Int) {
        let id = surfaceID ?? UUID().uuidString
        surfaceID = id
        let args: [String] = if case .launch(_, let arguments) = source { arguments } else { [] }
        // task-owner: the session cancels this registration on close or restart.
        launching = Task { [weak self, runtime] in
            let result: Result<RemoteLayerHelperRuntime.SurfaceRegistration, any Error>
            do {
                result = .success(try await runtime.registerSurface(id: id, args: args, once: once,
                                                                    onMessage: { [weak self] message in self?.handle(message) },
                                                                    onClose: { [weak self] reason in self?.channelClosed(reason) }))
            } catch { result = .failure(error) }
            guard let self, self.generation == generation else {
                if case .success(let registration) = result { registration.channel.close() }
                return
            }
            self.launching = nil
            self.launchedShared(result, generation: generation)
        }
    }

    private func launchedShared(_ result: Result<RemoteLayerHelperRuntime.SurfaceRegistration, any Error>, generation: Int) {
        switch result {
        case .success(let registration):
            self.channel = registration.channel
            self.pid = registration.pid
            self.launchedSharedState(registration)
            if let ready = runtime?.ready { handle(.ready(ready)) }
        case .failure(let error):
            lastError = "\(error)"
            let block = RemoteLayerHelperBlock(error)
            set(block.map(Phase.blocked) ?? .ended(reason: "\(error)", crashed: true))
            return
        }
        if readySeen { sendHelloIfReady(); return }
        readyTimer.schedule(after: Self.readyTimeout) { @MainActor [weak self] in
            guard let self, self.generation == generation else { return }
            self.readyWaitEnded()
        }
        sendHelloIfReady()
    }

    private func launchedSharedState(_ registration: RemoteLayerHelperRuntime.SurfaceRegistration) {
        setPreview(registration.preview)
        access.set(registration.standing, facts: registration.facts)
        if let app = registration.app { onApp?(app) }
        _ = resizing.started()
    }

    func armHangCheck() {
        guard hangWaitsFor == nil else { return }
        let waitingFor = sentSeq
        hangWaitsFor = waitingFor
        hangTimer.schedule(after: Self.hangTimeout) { @MainActor [weak self] in self?.hangCheckFired(waitingFor) }
    }

    private func hangCheckFired(_ waitingFor: UInt64) {
        // A cancel after the timer claimed its fire still runs this: only the armed check counts.
        guard hangWaitsFor == waitingFor else { return }
        hangWaitsFor = nil
        // Not ready yet: a helper still starting, or a program that never connects (``readyTimeout``), not a hang.
        guard readySeen else { return }
        if ackedSeq < waitingFor, channel != nil {
            set(.notResponding)
        } else if ackedSeq < sentSeq {
            armHangCheck()  // later input is still out: give it its own deadline
        }
    }

    func cancelHangCheck() {
        hangWaitsFor = nil
        hangTimer.cancel()
    }

}
