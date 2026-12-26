//! How a terminal incarnation ended (its [`TerminalEnd`], with provenance)
//! and the hosted termination handshake that waits for that end.

use super::*;

impl Surface {
    pub fn terminal_exit(&self) -> Option<TerminalExit> {
        self.terminal_end().map(|end| end.exit().clone())
    }

    /// How this incarnation ended, with its provenance.
    pub(crate) fn terminal_end(&self) -> Option<TerminalEnd> {
        self.as_pty().and_then(|pty| pty.exit.lock().unwrap().clone())
    }

    /// Record how a never-started placeholder terminal ended (e.g. PTY exhaustion on create),
    /// so clients see its structured `end` immediately on the initial tab placement.
    pub(crate) fn set_terminal_end(&self, end: TerminalEnd) {
        if let Some(pty) = self.as_pty() {
            *pty.exit.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(end);
        }
    }

    /// Record a process end on a test runtime, as a host's Exit frame does.
    #[cfg(test)]
    pub(crate) fn record_process_end_for_test(&self, exit: TerminalExit) {
        if let Some(pty) = self.as_pty() {
            *pty.exit.lock().unwrap() = Some(TerminalEnd::ProcessEnded(exit));
        }
    }

    /// Whether [`Self::begin_host_termination`] would signal a terminal host
    /// (`Some`) rather than report a local runtime (`None`). It only reads
    /// the runtime kind; it never waits for the host.
    #[cfg(any(unix, windows))]
    pub(crate) fn has_host_termination(&self) -> bool {
        let Some(pty) = self.as_pty() else { return false };
        if pty.host_identity.is_none() || pty.host_exit_record_path.is_none() {
            return false;
        }
        !matches!(&*pty.runtime.lock().unwrap(), PtyRuntime::Local { .. })
    }

    /// Ask a hosted terminal to exit through its existing owner connection,
    /// without waiting for a receipt or the exit. Local terminals return
    /// `None` and keep their existing kill path. Pass the result to
    /// [`Self::wait_for_host_exit`], whose durable exit receipt is the
    /// authoritative completion.
    #[cfg(any(unix, windows))]
    pub(crate) fn begin_host_termination(&self) -> anyhow::Result<Option<HostTermination>> {
        let Some(pty) = self.as_pty() else { return Ok(None) };
        let Some(identity) = pty.host_identity.clone() else { return Ok(None) };
        let Some(path) = pty.host_exit_record_path.clone() else { return Ok(None) };
        let observed = pty.stream_progress.revision();
        let already_exited = {
            let runtime = pty.runtime.lock().unwrap();
            match &*runtime {
                PtyRuntime::Hosted(host) => {
                    host.request_termination().map_err(|error| {
                        anyhow::anyhow!("send terminal-host termination: {error}")
                    })?;
                    false
                }
                PtyRuntime::ExitedHosted => true,
                PtyRuntime::Local { .. } => return Ok(None),
            }
        };
        Ok(Some(HostTermination { identity, path, observed, already_exited }))
    }

    /// Wait for the ordered host stream to publish the durable exit receipt
    /// after [`Self::begin_host_termination`].
    #[cfg(any(unix, windows))]
    pub(crate) fn wait_for_host_exit(
        &self,
        termination: HostTermination,
        deadline: Instant,
    ) -> anyhow::Result<(PathBuf, crate::terminal_host_runtime::TerminalHostExitRecord)> {
        let pty = self
            .as_pty()
            .ok_or_else(|| anyhow::anyhow!("terminal host termination lost its PTY runtime"))?;
        let HostTermination { identity, path, mut observed, already_exited } = termination;
        loop {
            if let Some(end) = pty.exit.lock().unwrap().clone() {
                return Ok((
                    path,
                    crate::terminal_host_runtime::TerminalHostExitRecord::new(
                        &identity,
                        end.exit().clone(),
                    ),
                ));
            }
            anyhow::ensure!(
                !already_exited,
                "terminal host exited without publishing an exit outcome"
            );
            observed =
                pty.stream_progress.wait_for_change(observed, deadline).ok_or_else(|| {
                    anyhow::anyhow!("terminal host did not exit before the close deadline")
                })?;
        }
    }

    #[cfg(any(unix, windows))]
    pub(crate) fn terminal_host_exit_sidecar(
        &self,
    ) -> Option<(PathBuf, crate::terminal_host_runtime::TerminalHostExitRecord)> {
        let pty = self.as_pty()?;
        let path = pty.host_exit_record_path.clone()?;
        let identity = pty.host_identity.as_ref()?;
        let exit = pty.exit.lock().unwrap().as_ref()?.exit().clone();
        Some((path, crate::terminal_host_runtime::TerminalHostExitRecord::new(identity, exit)))
    }
}

#[cfg(any(unix, windows))]
pub(super) fn mark_hosted_runtime_exited(
    pty: &PtySurface,
    identity: &crate::terminal_host_runtime::TerminalHostIdentity,
) {
    let mut runtime = pty.runtime.lock().unwrap();
    let matches = match &*runtime {
        PtyRuntime::Hosted(host) => host.identity() == *identity,
        PtyRuntime::ExitedHosted | PtyRuntime::Local { .. } => false,
    };
    if matches {
        if let PtyRuntime::Hosted(host) = &*runtime {
            host.disconnect();
        }
        pty.replace_runtime(&mut runtime, PtyRuntime::ExitedHosted);
        pty.supports_clear_history_key_fallback.store(false, Ordering::Release);
        drop(runtime);
        pty.finish_hosted_exit();
    }
}

pub(super) fn publish_local_exit_if_ready(surface: &Arc<Surface>) {
    let Some(pty) = surface.as_pty() else { return };
    if !pty.local_pty_drained.load(Ordering::Acquire) || pty.exit.lock().unwrap().is_none() {
        return;
    }
    // A holder terminal the daemon left for its shutdown did not end.
    #[cfg(unix)]
    if let PtyRuntime::Local { holder: Some(holder), .. } = &*pty.runtime.lock().unwrap()
        && holder.is_detached()
    {
        return;
    }
    if pty.exit_notified.compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire).is_err()
    {
        return;
    }
    // A local or holder PTY has already published its final frame at EOF.
    // Let a later viewer replay that frame just like a hosted exit. A lost
    // host has no confirmed final screen and must still refuse attachment.
    if matches!(surface.terminal_end(), Some(TerminalEnd::ProcessEnded(_))) {
        pty.host_connection_state
            .store(TerminalHostConnectionState::Exited as u8, Ordering::Release);
    }
    pty.dead.store(true, Ordering::Release);
    // A dead stream is never resumed: its ring goes with the shell, not the tab.
    pty.snapshot_position.ring.release();
    release_ended_local_pty(pty);
    if let Some(mux) = pty.mux.upgrade() {
        mux.surface_exited(surface.id);
    }
}

/// The process ended and its output drained: the local runtime lets its PTY go now, not when the
/// last tab showing the final screen closes. A holder terminal's runtime held four descriptors of
/// the master (the custody dup, the adopted master, its writer and the input writer's copy) and
/// the holder let its own go with the shell, so every ended terminal with a kept tab, a parked
/// shell, or a restored shell that exited held one of the machine's PTYs for as long as its tab
/// stayed (2026-12-04: the Nightly daemon held 165 dead PTYs next to 317 live ones, the Mac's
/// 511 ran out, and the PTY reclaim parked more idle shells, whose PTYs stayed held too). The tab
/// keeps its final screen as a terminal an exited host leaves (`ExitedHosted`): keystrokes are
/// dropped, receipted input fails, and close has nothing left to end.
#[cfg(any(unix, windows))]
fn release_ended_local_pty(pty: &PtyTerminalRuntime) -> bool {
    let ended = {
        let mut runtime = pty.runtime.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !matches!(&*runtime, PtyRuntime::Local { .. }) {
            return false;
        }
        let ended = std::mem::replace(&mut *runtime, PtyRuntime::ExitedHosted);
        pty.replace_runtime(&mut runtime, PtyRuntime::ExitedHosted);
        pty.supports_clear_history_key_fallback.store(false, Ordering::Release);
        ended
    };
    // Closed outside the runtime lock: dropping a holder terminal's last handle closes fds only.
    drop(ended);
    true
}

#[cfg(not(any(unix, windows)))]
fn release_ended_local_pty(_pty: &PtyTerminalRuntime) -> bool {
    false
}

impl Surface {
    /// The guard of the PTY reclaim: an ended terminal (its exit published) whose local runtime
    /// still holds its PTY lets it go. `true` when it held one; every end releases it already
    /// ([`release_ended_local_pty`]), so a `true` names a path that ended a terminal without it.
    pub(crate) fn release_ended_pty(&self) -> bool {
        let Some(pty) = self.as_pty() else { return false };
        pty.dead.load(Ordering::Acquire) && release_ended_local_pty(pty)
    }
}

#[cfg(windows)]
pub(super) fn close_local_terminal_master_after_exit(surface: &Arc<Surface>) {
    let Some(pty) = surface.as_pty() else { return };
    let master = {
        let mut runtime = pty.runtime.lock().unwrap();
        let PtyRuntime::Local { master, .. } = &mut *runtime else { return };
        master.take()
    };
    // portable-pty's ConPTY reader keeps a separate output handle. Closing
    // the master closes the pseudoconsole, which lets that reader drain the
    // final bytes and then observe EOF.
    drop(master);
}

#[cfg(not(windows))]
pub(super) fn close_local_terminal_master_after_exit(_surface: &Arc<Surface>) {}
