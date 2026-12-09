//! Process probes and process-group signals (cx-ko2e `ProcessProbe` and
//! `ProcessTree` seams, Unix side). Moved from `unix/unadoptable.rs`.

/// Positive proof that no process has `pid` (ESRCH), or that it exited and
/// waits to be reaped (a zombie). Permission errors and live processes are not
/// proof.
pub(crate) fn process_definitely_absent(pid: u32) -> bool {
    if libc::pid_t::try_from(pid).is_err() {
        return true;
    }
    cmux_process::pid::gone(pid)
}

/// SIGKILL the process group `pid` leads. Ok(false) when the signal was not
/// delivered; an error when `pid` is not a valid process id.
pub(crate) fn kill_process_group(pid: u32) -> anyhow::Result<bool> {
    let pid = libc::pid_t::try_from(pid)?;
    // SAFETY: the caller proved `pid` leads a live process group it owns.
    Ok(unsafe { libc::killpg(pid, libc::SIGKILL) } == 0)
}
