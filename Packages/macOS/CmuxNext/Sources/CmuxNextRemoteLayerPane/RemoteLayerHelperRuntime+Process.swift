import CmuxNextWakeups
import CmuxRemoteLayerWire
import Darwin

extension RemoteLayerHelperRuntime {
    /// Installation is part of the shared task. Even its first waiter sees the
    /// installed channel. A Show Once decision is consumed by this launch alone.
    func ensureStarted(once: RemoteLayerHelperSigner?) async throws {
        if let startTask { return try await startTask.value }
        if channel != nil { return }
        retry.cancel()
        generation += 1
        let run = generation
        let launcher: any RemoteLayerHelperLaunching
        if supervising, let helperID, var checked = self.launcher as? RemoteLayerHelperLauncher {
            checked.backgroundID = helperID
            launcher = checked
        } else { launcher = self.launcher }
        // task-owner: invalidate cancels an outstanding launch and reaps a late child.
        let task = Task { [weak self, launcher, source] in
            let started = try await launcher.start(source, once: once)
            guard let self, self.generation == run, !self.quitting else {
                Darwin.close(started.fd)
                if started.pid > 0 {
                    Darwin.kill(started.pid, SIGKILL)
                    launcher.watchExit(of: started.pid) { _ in }
                }
                throw CancellationError()
            }
            install(started, run: run)
        }
        startTask = task
        defer { if generation == run { startTask = nil } }
        try await task.value
    }

    private func install(_ started: RemoteLayerHelperHandle, run: Int) {
        handle = started
        helperID = started.standing.id
        if case .launch = source, let enabled = started.standing.openAtLaunch { supervising = enabled }
        exit = nil
        let ending = RemoteLayerHelperEnding(pid: started.pid)
        self.ending = ending
        legacyAnswers = RemoteLayerFenceAnswers()
        let runStorage = storage.map { RemoteLayerRunStorage(handle: started, service: $0) }
        self.runStorage = runStorage
        channel = RemoteLayerMainChannel(fd: started.fd, label: "cmux.remote-layer.helper-runtime", peek: legacyAnswers.peek,
            onMessage: { [weak self] message in
                guard let self, self.generation == run else {
                    // A helper that was told to quit saves its last changes (``stop()``).
                    _ = runStorage?.take(message)
                    return
                }
                self.receive(message)
            }, onClose: { [weak self] reason in
                guard let self, self.generation == run else { return }
                self.closed(reason)
            })
        runStorage?.send = { [weak channel] in channel?.send($0) ?? false }
        launcher.watchExit(of: started.pid) { [weak self] status in
            ending.markEnded()
            MainDelivery().run { [weak self] in
                guard let self, self.generation == run else { return }
                self.exit = status
                self.closed(.endOfStream)
            }
        }
        connectionTimeout.schedule(after: RemoteLayerPaneSession.readyTimeout) { @MainActor [weak self] in
            guard let self, self.generation == run, self.ready == nil else { return }
            self.forceQuit()
        }
        stable.schedule(after: .seconds(60)) { @MainActor [weak self] in
            guard let self, self.generation == run, self.ready != nil else { return }
            self.backoff.reset()
        }
    }

    func forceQuit() {
        ending?.killUnlessEnded()
        channel?.close()
    }

    private func invalidate(closing: Bool = true) {
        generation += 1
        startTask?.cancel()
        startTask = nil
        stable.cancel()
        retry.cancel()
        connectionTimeout.cancel()
        if closing { channel?.close() }
        channel = nil
        runStorage?.end()
        runStorage = nil
        handle = nil
        ready = nil
        sentHello = false
        earlyTitle = nil
        firstID = nil
        pending.removeAll()
        ending = nil
    }

    func stop() {
        supervising = false
        let ending = ending
        // One that saves through cmux gets to send its last changes: cmux reads on until it closes its end.
        let saving = ready?.storage == true ? channel : nil
        channel?.send(.quit)
        invalidate(closing: saving == nil)
        surfaces.removeAll()
        if saving != nil || (ending?.pid ?? 0) > 0 {
            let grace = DemandTimer(owner: "remote-layer.helper.quit")
            grace.schedule(after: RemoteLayerPaneSession.quitGrace) { @MainActor [grace] in
                _ = grace
                ending?.killUnlessEnded()
                saving?.close()
            }
        }
    }

    func closed(_ reason: RemoteLayerChannel.CloseReason) {
        guard channel != nil else { return }
        // EOF can beat waitpid even on an intentional exit. Give the watcher
        // time to classify it before treating a disconnected child as broken.
        if exit == nil, let ending, ending.pid > 0 {
            let run = generation
            connectionTimeout.schedule(after: .milliseconds(200)) { @MainActor [weak self] in
                guard let self, self.generation == run else { return }
                ending.killUnlessEnded()
            }
            return
        }
        if exit?.isClean == true { supervising = false }
        invalidate()
        for surface in Array(surfaces.values) { surface.onClose(reason) }
        guard supervising, !quitting else { surfaces.removeAll(); return }
        scheduleRestart()
    }

    private func scheduleRestart() {
        let previous = generation
        retry.schedule(after: backoff.next()) { @MainActor [weak self] in
            guard let self, self.generation == previous, self.supervising, !self.quitting else { return }
            do {
                try await self.ensureStarted(once: nil)
                self.bootstrap()
                for surface in self.surfaces.values {
                    if let state = surface.state { surface.send(.surfaceState(state)) }
                    if let activation = surface.activation { surface.send(.activation(activation)) }
                }
            } catch RemoteLayerHelperLauncher.Failure.backgroundDisabled {
                self.supervising = false
                for surface in Array(self.surfaces.values) { surface.onClose(.endOfStream) }
                self.stop()
            } catch {
                if self.supervising, !self.quitting, self.channel == nil { self.scheduleRestart() }
            }
        }
    }
}
