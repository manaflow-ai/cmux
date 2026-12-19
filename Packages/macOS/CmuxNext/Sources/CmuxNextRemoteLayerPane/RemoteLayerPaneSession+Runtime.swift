import Foundation
import CmuxRemoteLayerWire

extension RemoteLayerPaneSession {
    private func startShared(_ runtime: RemoteLayerHelperRuntime, source: RemoteLayerHelperSource,
                             once: RemoteLayerHelperSigner?, generation: Int) {
        let id = surfaceID ?? UUID().uuidString
        surfaceID = id
        let args: [String] = if case .launch(_, let arguments) = source { arguments } else { [] }
        launching = Task { [weak self, runtime] in
            let result: Result<RemoteLayerHelperRuntime.SurfaceRegistration, any Error>
            do {
                result = .success(try await runtime.registerSurface(id: id, args: args, once: once,
                                                                    onMessage: { [weak self] message in self?.handle(message) },
                                                                    onClose: { [weak self] reason in self?.channelClosed(reason) }))
            } catch { result = .failure(error) }
            guard let self, self.generation == generation else { return }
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
        case .failure(let error):
            lastError = "\(error)"
            let block = RemoteLayerHelperBlock(error)
            set(block.map(Phase.blocked) ?? .ended(reason: "\(error)", crashed: true))
            return
        }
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
        resizing.started()
    }
}
