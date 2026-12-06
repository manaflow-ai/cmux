//! The Codex pool's holds on the processes it starts (`codex_pool.rs`): the relay's on a version
//! check (`quick_output`: ended within its bound, else killed) and on the keeper it started
//! (reaped when it ends), and the keeper's on its shared app-server (`serve`: hearing that the
//! server exited, and ending it). Each is a `cmux_process` child: dropped while it runs, it and
//! its process group are ended and reaped.

use std::time::{Duration, Instant};

#[cfg(unix)]
use super::signal_group;

/// Whether `child` ended within `limit`: its exit event (`wait_timeout`), else, on a host with
/// none (Linux without `pidfd_open`: before 5.3, or a sandbox that refuses it), a check every
/// 10 ms until the same deadline, as the version check did before. None when neither can tell.
pub(super) fn ended_within(child: &mut cmux_process::Child, limit: Duration) -> Option<bool> {
    let deadline = Instant::now() + limit;
    if let Ok(status) = child.wait_timeout(limit) {
        return Some(status.is_some());
    }
    while child.try_wait().ok()?.is_none() {
        if Instant::now() >= deadline {
            return Some(false);
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    Some(true)
}

/// Reap `keeper`, detached (`start_keeper`: it outlives the relay that started it), whenever it
/// ends while this relay still runs, so a relay that runs on leaves no zombie. The thread does
/// only that wait: it ends with the keeper's reap (or with this process). `None` when no thread
/// could start; the handle is the test's.
#[cfg(unix)]
pub(super) fn reap_when_it_ends(
    mut keeper: cmux_process::Child,
) -> Option<std::thread::JoinHandle<()>> {
    std::thread::Builder::new()
        .name("codex-pool-keeper-reap".into())
        .spawn(move || {
            let _ = keeper.wait();
        })
        .ok()
}

/// How often the keeper checks for the server's exit on a host with no exit event.
#[cfg(unix)]
const EXIT_CHECK: Duration = Duration::from_millis(100);

/// The server's exit as the keeper hears it: the kernel's exit event (`proc_exit`: a pidfd, a
/// kqueue), which leaves the server unreaped, so its group id is still its own when the keeper
/// signals the group; on a host with none (Linux before 5.3), a check every [`EXIT_CHECK`].
#[cfg(unix)]
pub(super) enum ServerExit {
    Event(tokio::sync::oneshot::Receiver<()>),
    Check,
    Heard,
}

#[cfg(unix)]
impl ServerExit {
    /// Arms the exit event for `child`, the server the keeper just started.
    pub(super) fn watch(child: &cmux_process::Child) -> Self {
        let (exited, heard) = tokio::sync::oneshot::channel();
        let on_exit = move || {
            let _ = exited.send(());
        };
        match crate::proc_exit::watch(child.id(), None, on_exit) {
            Ok(()) => Self::Event(heard),
            Err(error) => {
                eprintln!(
                    "acpmux codex-pool-serve: no exit event for the app-server ({error}); checking every {} ms",
                    EXIT_CHECK.as_millis()
                );
                Self::Check
            }
        }
    }

    /// Returns once the server exited.
    pub(super) async fn ended(&mut self, child: &mut cmux_process::Child) {
        match self {
            Self::Event(heard) => {
                let _ = heard.await;
                *self = Self::Heard;
            }
            Self::Check => {
                while matches!(child.try_wait(), Ok(None)) {
                    tokio::time::sleep(EXIT_CHECK).await;
                }
            }
            Self::Heard => {}
        }
    }
}

/// End the server as Codex ends on its own (SIGTERM: it finishes what it writes), then kill it,
/// and reap it. With the exit event every signal goes before the reap, while the group id is
/// still the server's.
#[cfg(unix)]
pub(super) async fn end_server(
    child: &mut cmux_process::Child,
    exit: &mut ServerExit,
    group: Option<u32>,
) {
    signal_group(group, libc::SIGTERM);
    if tokio::time::timeout(Duration::from_secs(10), exit.ended(child)).await.is_err() {
        let _ = child.kill();
    }
    signal_group(group, libc::SIGKILL);
    let _ = child.wait();
}
