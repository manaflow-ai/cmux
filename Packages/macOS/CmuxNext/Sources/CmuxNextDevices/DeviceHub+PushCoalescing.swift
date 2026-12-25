import CmuxNextWakeups

/// Coalesces push-triggered device-list reads and retries failed startup reads.
/// A device lifecycle sequence (register, WebSocket upgrade, screen-share update, mac-screen update)
/// broadcasts a burst of `devices.changed` frames; without pacing, each frame triggers a sequential
/// full `GET /v1/devices` read on the socket receive loop.
extension DeviceHub {
    /// Leading-edge read on the first `devices.changed` push outside ``devicesPushInterval``; any
    /// further pushes inside the window share one trailing read when the window ends.
    func handleDevicesChangedPush() async {
        guard !devicesPushWindow.isScheduled else {
            devicesChangedInWindow = true
            return
        }
        armDevicesPushWindow()
        await refreshDevices()
    }

    func armDevicesPushWindow() {
        devicesChangedInWindow = false
        let run = generation
        devicesPushWindow.schedule(after: devicesPushInterval, reason: "device-hub.devices-push") { @MainActor [weak self] in
            guard let self, run == generation, devicesChangedInWindow else { return }
            armDevicesPushWindow()
            devicesPushTask?.cancel()
            // task-owner: one trailing devices-list read for pushes received during the window; cancelled in stopSocket().
            devicesPushTask = Task { [weak self] in
                await self?.refreshDevices()
            }
        }
    }

    func cancelDevicesPushWindow() {
        devicesPushWindow.cancel()
        devicesChangedInWindow = false
        devicesPushTask?.cancel()
        devicesPushTask = nil
    }

    /// Retries the device list after a failed startup read until one succeeds, so Your Devices never
    /// stays on "Loading" when the socket cannot connect.
    func readListUntilListed(run: Int) async {
        var backoff = Backoff(initial: listRetryDelay, maximum: max(listRetryDelay, .seconds(60)))
        // wakeup-allow: each failed read awaits Backoff.wait; ends on a listed read, cancel or a new run.
        while !Task.isCancelled, run == generation, !devicesListed {
            // concurrency-allow: Backoff.wait is an async sleep after a failure, not a blocking wait.
            do { try await backoff.wait(owner: "device-hub.list-retry") } catch { return }
            guard !Task.isCancelled, run == generation, !devicesListed else { return }
            await refreshDevices()
        }
    }
}
