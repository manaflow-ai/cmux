//! Account for a shell that outlives its direct parent. This host runs one
//! harness on one runtime thread. A Linux orphan from that harness comes
//! back to the host, so no machine-wide process enumeration is needed.
//! An inherited harness (adoption), or a host without this kernel feature,
//! cannot prove a silent child absent and declines a conditional interrupt.

use std::sync::OnceLock;
use tokio::signal::unix::{Signal, SignalKind, signal};

static HELD: OnceLock<u32> = OnceLock::new();

pub(super) fn watch() -> Option<Signal> {
    let children = signal(SignalKind::child()).ok()?;
    // SAFETY: this sets a boolean on the dedicated host. It is not
    // inherited on fork. It does not change a live child's parent.
    let result = unsafe { libc::prctl(libc::PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) };
    (result == 0).then_some(children)
}

pub(super) fn hold(mut children: Signal, leader: u32) {
    let _ = HELD.set(leader);
    tokio::spawn(async move {
        while children.recv().await.is_some() {
            // SIGCHLD can coalesce. Reap every returned orphan, but leave
            // the harness's exit to wait_exit_unreaped and Child::wait.
            while reap_returned(leader) {}
        }
    });
}

pub(crate) fn owns_only(root: u32) -> bool {
    HELD.get() == Some(&root)
        && crate::cpu_class::held_children(std::process::id()).is_some_and(|ids| ids == [root])
}

fn reap_returned(leader: u32) -> bool {
    // This runtime thread forks only the harness. Synchronous helpers
    // on blocking threads own their own wait statuses. Exclude them.
    let flags = libc::WEXITED | libc::WNOHANG | libc::WNOWAIT | libc::__WNOTHREAD;
    // SAFETY: waitid fills siginfo for an exited child of this thread.
    // Keep WNOWAIT until we know the child is not the held leader.
    unsafe {
        let mut info: libc::siginfo_t = std::mem::zeroed();
        if libc::waitid(libc::P_ALL, 0, &mut info, flags) != 0 {
            return std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted;
        }
        let pid = info.si_pid();
        if pid <= 1 || u32::try_from(pid).ok() == Some(leader) {
            return false;
        }
        let reaped = libc::waitpid(pid, std::ptr::null_mut(), libc::WNOHANG | libc::__WNOTHREAD);
        reaped == pid
            || (reaped < 0
                && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted)
    }
}
