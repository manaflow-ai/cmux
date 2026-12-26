import AppKit
import CmuxNextHomeEngine
import Foundation

extension HomeService {
    /// Points the Chief home's links at this app (ChiefAppLinks): on Home
    /// open and whenever the app becomes active after Home opened.
    func publishAppLinks() {
        let home = chief.home
        let control = services.environment.launch.socketPath
        let local = services.machines.local.connection
        // task-owner: one endpoint read, then two link renames; ends at once
        Task { [weak self] in
            let daemon = await local?.endpoint?.socketPath
            ChiefAppLinks.publish(home: home, controlSocket: control, daemonSocket: daemon)
            self?.publishedDaemonSocket = daemon ?? self?.publishedDaemonSocket
        }
    }

    /// Takes the links when no running app holds them (``ChiefAppLinks/unclaimed(home:)``), also
    /// before Home opens: the Chief's agents keep running after the app that published the links
    /// quit, and reach this app only through them.
    func claimUnclaimedAppLinks() {
        let home = chief.home
        // task-owner: one link read and connect probe off the main actor; ends at once
        Task.detached { [weak self] in
            guard await ChiefAppLinks.unclaimed(home: home) else { return }
            await self?.publishAppLinks()
        }
    }

    /// Republishes the links when this app becomes active again (once Home opened), and takes
    /// links no running app holds on every activation.
    func observeActivation() {
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in
            // task-owner: one hop to the main actor per activation
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Before Home opens only unclaimed links are taken; the clipboard read stays Home's.
                guard self.homeOpened else { self.claimUnclaimedAppLinks(); return }
                self.clipboardHistory.appDidBecomeActive()  // the + menu's copies made in other apps
                self.publishAppLinks()
                self.requests.refresh()
            }
        }
    }

    /// Quit's save step: the Home cache's last batch reaches disk (written on the cache actor;
    /// the quit only waits), before the process can end.
    func flushCacheForQuit() async {
        await homeStore.flushCache()
    }

    /// Quit: the links that still point at this app go (another build that took them over keeps
    /// them). The cache was written by the quit's save step (``flushCacheForQuit()``).
    func applicationWillTerminate() {
        settleWatch?.cancel()
        if homeListPrimed { sidebarLaunch.flush() }
        ChiefAppLinks.unpublish(home: chief.home, controlSocket: services.environment.launch.socketPath,
                                daemonSocket: publishedDaemonSocket)
    }
}
