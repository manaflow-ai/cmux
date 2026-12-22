import Foundation
import CmuxNextWakeups
import CmuxRemoteLayerWire
public import Darwin

extension RemoteLayerPaneSession {
    func resolve(_ owner: RemoteLayerPanes, source: RemoteLayerHelperSource,
                 once: RemoteLayerHelperSigner?, generation: Int) {
        if let (runtime, request) = owner.requesting {
            self.runtime = runtime
            startShared(runtime, source: source, once: nil, generation: generation, request: request)
            return
        }
        // task-owner: closing or replacing the tab cancels this lookup.
        launching = Task { [weak self] in
            let runtime = await owner.runtime(for: source)
            guard let self, self.generation == generation else { return }
            self.runtime = runtime
            self.startShared(runtime, source: source, once: once, generation: generation)
        }
    }

    func startShared(_ runtime: RemoteLayerHelperRuntime, source: RemoteLayerHelperSource,
                     once: RemoteLayerHelperSigner?, generation: Int, request: RemoteLayerMessage.SurfaceRequest? = nil) {
        let id = surfaceID ?? UUID().uuidString
        surfaceID = id
        let args: [String] = if case .launch(_, let arguments) = source { arguments } else { request?.args ?? [] }
        let run = runtime.generation
        // task-owner: the session cancels this registration on close or restart.
        launching = Task { [weak self, runtime] in
            let result: Result<RemoteLayerHelperRuntime.SurfaceRegistration, any Error>
            do {
                if request != nil, runtime.generation != run || !runtime.isRunning { throw CancellationError() }
                result = .success(try await runtime.registerSurface(id: id, args: args, identity: self?.identity, once: once,
                                                                    onMessage: { [weak self] message in self?.handle(message) },
                                                                    onClose: { [weak self] reason in self?.channelClosed(reason) }))
            } catch { result = .failure(error) }
            guard let self, self.generation == generation else {
                if case .success(let registration) = result { registration.channel.close() }
                return
            }
            self.launching = nil
            self.launchedShared(result, generation: generation)
            if let request, let channel = self.channel {
                if let title = request.title { self.handle(.title(.init(text: title))) }
                if !self.helloSent {
                    self.helloSent = channel.send(.hello(runtime.backgroundGreeting))
                    self.setSurfaceState(.hidden, reason: .tabSwitched)
                }
            }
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
            set(block.map(Phase.blocked) ?? .ended(reason: Self.endReason(error), crashed: true))
            return
        }
        if readySeen { sendHelloIfReady(); return }
        readyTimer.schedule(after: Self.readyTimeout) { @MainActor [weak self] in
            guard let self, self.generation == generation else { return }
            self.readyWaitEnded()
        }
        sendHelloIfReady()
    }

    /// The reason a pane shows when its helper could not take it: readable copy for the refusals cmux expects, the
    /// error itself otherwise.
    static func endReason(_ error: any Error) -> String {
        switch error {
        case RemoteLayerHelperRuntime.Failure.legacyHelperSupportsOneSurface: RemoteLayerStrings.legacyOneSurface
        default: "\(error)"
        }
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
        // Its pane waits for what it saved (or its tab): cmux has not sent the input yet.
        if let surfaceID, runtime?.waitsForStorage(surfaceID) == true { return armHangCheck() }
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

    /// Kills the helper (Force Quit on a hung helper, or the crash check). Its pid, or 0 when cmux does not own one.
    @discardableResult
    public func forceQuit() -> pid_t {
        let killed = pid
        if endedByCmux == nil { endedByCmux = RemoteLayerStrings.forcedToQuit }
        if let runtime { runtime.forceQuit() }
        else if killed > 0 { Darwin.kill(killed, SIGKILL) }
        else { channel?.close() }
        return killed
    }

    func readyWaitEnded() {
        guard !readySeen, channel != nil else { return }
        lastError = RemoteLayerStrings.didNotConnect
        endedByCmux = lastError
        forceQuit()
    }
}
