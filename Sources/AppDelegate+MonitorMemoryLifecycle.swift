import AppKit
import CmuxWindowing
import CoreGraphics

/// Display-change and session-activity wiring for per-monitor window memory,
/// plus the recovery for windows macOS moves to another display while the
/// screen is locked or asleep and the connected displays stay the same
/// (issue #1620).
///
/// That case never changes the display configuration signature, so the
/// per-configuration restore does not run and the moved frame would be
/// remembered as the user's. `InactiveDisplayRecovery` owns the episode:
/// frames are not remembered from the lock until the recovery ends, and once
/// the session is back each window sitting on a different display than the
/// one remembered for it is put back. The recovery ends when the user drags a
/// window, after its restore budget, or when its window passes. Typing and
/// clicking do not end it: macOS can move a window seconds after the unlock.
extension AppDelegate {
    static let inactiveDisplayRecoveryNotification = Notification.Name(
        "com.cmuxterm.app.inactiveDisplayRecovery"
    )

    func makeMonitorMemoryLifecycleObservers() -> [NSObjectProtocol] {
        registerDisplayReconfigurationCallbackIfNeeded()
        // Created up front so a wake that arrives behind the lock screen can
        // already read the observed lock state.
        _ = ScreenLockObserver.shared
        return makeDisplayChangeObservers() + makeSessionActivityObservers()
    }

    private func makeDisplayChangeObservers() -> [NSObjectProtocol] {
        let displayReconfigurationObserver = NotificationCenter.default.addObserver(
            forName: Self.displayReconfigurationNotification,
            object: self,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isBeginning = note.userInfo?["isBeginning"] as? Bool ?? false
                self.handleDisplayReconfiguration(isBeginning: isBeginning)
            }
        }

        let screenReconcileObserver = NotificationCenter.default.addObserver(
            forName: Self.screenChangeReconcileNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reconcileMainWindowFramesAfterScreenChange()
            }
        }

        let screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
#if DEBUG
                let names = NSScreen.screens.map(\.localizedName).joined(separator: ", ")
                cmuxDebugLog(
                    "monitorMemory.screenChange displays=\(NSScreen.screens.count) [\(names)]"
                )
#endif
                self.handleScreenParametersDidChange()
            }
        }
        return [displayReconfigurationObserver, screenReconcileObserver, screenParamsObserver]
    }

    /// Session switch-out is not observed here: its handler in
    /// `installLifecycleSnapshotObserversIfNeeded` opens the episode itself,
    /// ahead of the snapshot it saves.
    private func makeSessionActivityObservers() -> [NSObjectProtocol] {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let distributedCenter: NotificationCenter = DistributedNotificationCenter.default()
        let inactiveSignals: [(NotificationCenter, Notification.Name)] = [
            (distributedCenter, ScreenLockObserver.screenIsLockedNotification),
            (workspaceCenter, NSWorkspace.screensDidSleepNotification),
            (workspaceCenter, NSWorkspace.willSleepNotification),
        ]
        // The unlock notification is itself the proof that the session is
        // unlocked. Wakes can arrive behind the lock screen, so they ask.
        let activeSignals: [(NotificationCenter, Notification.Name, Bool?)] = [
            (distributedCenter, ScreenLockObserver.screenIsUnlockedNotification, true),
            (workspaceCenter, NSWorkspace.screensDidWakeNotification, nil),
            (workspaceCenter, NSWorkspace.didWakeNotification, nil),
            (workspaceCenter, NSWorkspace.sessionDidBecomeActiveNotification, nil),
        ]

        var observers: [NSObjectProtocol] = []
        for (center, name) in inactiveSignals {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.beginInactiveDisplayTransition() }
            })
        }
        for (center, name, sessionIsActiveAndUnlocked) in activeSignals {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.markInactiveDisplayRecoveryReady(
                        sessionIsActiveAndUnlocked: sessionIsActiveAndUnlocked
                    )
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: Self.inactiveDisplayRecoveryNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recoverWindowsMovedWhileSessionInactive() }
        })
        return observers
    }

    /// Opens a lock, sleep or session-switch episode: records where the user
    /// left each window, then stops remembering frames until the session is
    /// back and the windows macOS moved have been put back.
    func beginInactiveDisplayTransition() {
        guard !isTerminatingApp else { return }
        expireInactiveDisplayRecoveryIfDue()
        if !inactiveDisplayRecovery.blocksFrameCapture {
            // The last moment a frame is known to be the user's. The capture
            // firewall still rejects frames from an unsettled display change.
            for window in mainWindowsForVisibilityController() {
                captureWindowConfigFrame(window, reason: "sessionInactive")
            }
        }
        inactiveDisplayRecovery.sessionBecameInactive(
            signature: lastAppliedConfigurationSignature ?? currentDisplayConfigurationSignature()
        )
#if DEBUG
        cmuxDebugLog(
            "monitorMemory.inactive.begin " +
                "sig=\(Self.signatureLogToken(lastAppliedConfigurationSignature))"
        )
#endif
        updateInactiveDisplayRecoveryInteractionMonitor()
    }

    /// Opens the recovery once the session is active and unlocked again.
    ///
    /// - Parameter sessionIsActiveAndUnlocked: Pass `true` when the caller
    ///   already knows; `nil` asks the window server and the lock observer.
    func markInactiveDisplayRecoveryReady(sessionIsActiveAndUnlocked: Bool? = nil) {
        expireInactiveDisplayRecoveryIfDue()
        guard inactiveDisplayRecovery.blocksFrameCapture else { return }
        let isReady = sessionIsActiveAndUnlocked
            ?? MacPresenceMonitor.consoleSessionActiveAndUnlocked(
                sessionDictionary: CGSessionCopyCurrentDictionary() as? [String: Any],
                observedScreenLocked: ScreenLockObserver.shared.isLockedObserved
            )
#if DEBUG
        cmuxDebugLog("monitorMemory.inactive.ready sessionReady=\(isReady ? 1 : 0)")
#endif
        guard isReady, inactiveDisplayRecovery.sessionBecameActive(at: .now) else { return }
        updateInactiveDisplayRecoveryInteractionMonitor()
        scheduleInactiveDisplayRecoveryWhenIdle()
    }

    /// Ends a recovery whose window has passed. From then on a window that
    /// changes display was moved on purpose, and frames are remembered again.
    ///
    /// Checked where the recovery is consulted, so it needs no timer.
    func expireInactiveDisplayRecoveryIfDue() {
        guard inactiveDisplayRecovery.expire(at: .now) else { return }
#if DEBUG
        cmuxDebugLog("monitorMemory.inactive.finish reason=expired")
#endif
    }

    /// Queues the recovery pass for the next idle turn, so it runs after the
    /// window and display callbacks that are already pending.
    func scheduleInactiveDisplayRecoveryWhenIdle() {
        NotificationQueue.default.enqueue(
            Notification(name: Self.inactiveDisplayRecoveryNotification, object: self),
            postingStyle: .whenIdle,
            coalesceMask: [.onName, .onSender],
            forModes: nil
        )
    }

    /// Puts back the windows macOS moved to another display while the session
    /// was inactive, when the displays are still the ones the episode began
    /// with. Other window repair stays with the screen-change reconcile.
    func recoverWindowsMovedWhileSessionInactive() {
        expireInactiveDisplayRecoveryIfDue()
        guard inactiveDisplayRecovery.isRecovering,
              !isApplyingSessionRestore,
              !isTerminatingApp else {
            return
        }
        let displays = currentDisplayGeometries()
        guard let signature = displays.available
            .displayConfigurationSignature(isMirrored: Self.displaysAreMirrored())
        else { return }
        // A different signature means the displays themselves changed (or
        // the external is still waking): the configuration-change restore
        // owns that, and the episode stays open for the displays to return.
        if inactiveDisplayRecovery.allowsRestore(for: signature),
           restoreWindowsMovedOffRememberedDisplay(for: signature, displays: displays) {
            inactiveDisplayRecovery.recordRestore()
        }
    }

    /// Restores the remembered frame of each window that now sits on a
    /// different display than the one remembered for `signature`. Windows
    /// that only moved or resized on their own display are left alone.
    ///
    /// - Returns: Whether any window was moved.
    func restoreWindowsMovedOffRememberedDisplay(
        for signature: String,
        displays: (available: [SessionDisplayGeometry], fallback: SessionDisplayGeometry?)
    ) -> Bool {
        var restoredAny = false
        for window in mainWindowsForVisibilityController() {
            guard let window = window as? CmuxMainWindow,
                  !window.styleMask.contains(.fullScreen),
                  Self.shouldReconcileWindowAfterScreenChange(
                      isOnActiveSpace: window.isOnActiveSpace
                  ),
                  let context = contextForMainTerminalWindow(window),
                  let entry = windowConfigFrames[context.windowId]?.entry(for: signature),
                  let home = Self.display(for: entry.display, in: displays.available),
                  displays.available.window(at: window.frame, hasLeft: home),
                  let restored = Self.resolvedWindowFrame(
                      from: entry.frame,
                      display: entry.display,
                      availableDisplays: displays.available,
                      fallbackDisplay: displays.fallback
                  ),
                  !restored.equalTo(window.frame) else {
                continue
            }
#if DEBUG
            cmuxDebugLog(
                "monitorMemory.inactive.restore window=\(context.windowId.uuidString.prefix(8)) " +
                    "from={\(nsRectLogDescription(window.frame))} " +
                    "to={\(nsRectLogDescription(restored))}"
            )
#endif
            if window.cmuxWantsZoomedFrame {
                // The remembered frame is the zoomed one; keep the zoom intent.
                window.setFrameForManagedPlacement(restored, display: true)
            } else {
                window.setFrameForRestoredPlacement(restored, display: true)
            }
            restoredAny = true
        }
        return restoredAny
    }

    /// Keeps a local event monitor installed exactly while the session counts
    /// as inactive, so input can stand in for a missed unlock notification.
    /// Once the recovery is open, typing costs nothing extra.
    func updateInactiveDisplayRecoveryInteractionMonitor() {
        if inactiveDisplayRecovery.blocksFrameCapture, !inactiveDisplayRecovery.isRecovering {
            guard inactiveDisplayRecoveryInteractionMonitor == nil else { return }
            inactiveDisplayRecoveryInteractionMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
            ) { [weak self] event in
                self?.handleInputWhileSessionInactive(
                    sessionDictionary: CGSessionCopyCurrentDictionary() as? [String: Any]
                )
                return event
            }
        } else if let monitor = inactiveDisplayRecoveryInteractionMonitor {
            NSEvent.removeMonitor(monitor)
            inactiveDisplayRecoveryInteractionMonitor = nil
        }
    }

    /// Opens the recovery when input reaches the app although no unlock or
    /// wake notification did.
    ///
    /// `ScreenLockObserver` is not asked: a missed unlock leaves its lock state
    /// stuck, which is the case this covers. The window server's own state
    /// still rejects input synthesized while locked or switched out.
    func handleInputWhileSessionInactive(sessionDictionary: [String: Any]?) {
        guard !inactiveDisplayRecovery.isRecovering else { return }
        markInactiveDisplayRecoveryReady(
            sessionIsActiveAndUnlocked: MacPresenceMonitor.consoleSessionActiveAndUnlocked(
                sessionDictionary: sessionDictionary,
                observedScreenLocked: false
            )
        )
    }

    /// Ends the recovery when the user drags or resizes a window: from here
    /// on, a window that changes display was moved by the user.
    func finishInactiveDisplayRecoveryAfterUserPlacement() {
        guard inactiveDisplayRecovery.isRecovering else { return }
        inactiveDisplayRecovery.finish()
#if DEBUG
        cmuxDebugLog("monitorMemory.inactive.finish reason=userPlacement")
#endif
    }
}
