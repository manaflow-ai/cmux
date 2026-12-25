//! Child processes of the cmux daemon that inherit no descriptor they were
//! not given.
//!
//! The daemon is multithreaded and receives descriptors it must never pass
//! on: a terminal's PTY master and its output ring arrive over the holder
//! link (`SCM_RIGHTS`). macOS has no atomic close-on-exec for received
//! descriptors (no `MSG_CMSG_CLOEXEC`), and it has no `pipe2` either: between
//! `recvmsg` (or `pipe`) and the `fcntl(F_SETFD)` after it, a child another
//! thread spawns inherits the descriptor for its whole life. The receiver
//! cannot close that window. A spawn can: on macOS [`Command::spawn`] uses
//! `posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT`, so the child gets only
//! descriptors 0-2 and the ones named with [`Command::inherit_fd`], whatever
//! the rest of the process has open. No code runs between a fork and an exec
//! (there is no fork).
//!
//! On Linux and Windows [`Command`] runs `std::process::Command`: there the
//! kernel makes received descriptors (`MSG_CMSG_CLOEXEC`), pipes (`pipe2`) and
//! sockets (`SOCK_CLOEXEC`) close-on-exec atomically, so nothing is
//! inheritable by accident.
//!
//! The API copies `std::process`, so a call site changes its `use` line:
//!
//! ```no_run
//! use cmux_process::{Command, Stdio};
//!
//! let output = Command::new("git").args(["status", "--porcelain"]).stdin(Stdio::null()).output()?;
//! assert!(output.status.success());
//! # Ok::<(), std::io::Error>(())
//! ```
//!
//! Every child has an owner. A [`Child`] dropped while its child still runs
//! ends it: SIGTERM to the child (to its whole process group when it leads
//! one, as a child with no terminal does by default: [`Command::spawn`]),
//! SIGKILL after [`DROP_GRACE`], and a reap, the wait on a thread of its own
//! so the drop never blocks. That is where std differs: its dropped child
//! runs on unowned, which is how a machine collects orphans by the thousand.
//! A child that must outlive its handle (a daemon, a hold kept for a caller
//! that exits) calls [`Child::detach`] with the reason, and is dropped as std
//! drops one. Async tasks have the same rule in `cmux-scope`.
//!
//! Differences from `std::process::Command` on macOS: every signal starts at
//! its default disposition with an empty signal mask (std keeps ignored
//! signals ignored); there is no `pre_exec`, `uid` or `gid` ([`Command::new_session`]
//! and [`Command::process_group`] cover what the daemon's hooks did); a
//! descriptor other than 0-2 reaches the child only through
//! [`Command::inherit_fd`].
//!
//! [`Command::output_within`] and [`Command::status_within`] are the bounded calls: one
//! bound for the whole call, the child's process group ended at it, and an error that names
//! the program, so a hang is a bug report and never a stuck caller.
//!
//! [`Command::spawn_owned`] starts a child that dies with this process
//! (even by SIGKILL) and with its handle, its descendants too; a
//! [`ChildGroup`] gives the same to a `std` or `tokio` command, and a
//! [`GroupTether`] to a child that leads a group of its own.
//!
//! [`pid`] answers whether a process runs, a zombie counted as exited: every
//! liveness check in the cmux crates goes through it, never a bare `kill(pid, 0)`.

mod child;
mod command;
#[cfg(unix)]
mod exec;
mod group;
#[cfg(windows)]
pub mod job;
#[cfg(unix)]
pub mod pid;
#[cfg(target_vendor = "apple")]
mod spawn_apple;
mod stdio;
#[cfg(unix)]
mod wake;

pub use child::{Child, DROP_GRACE};
pub use command::{Command, OUTPUT_DRAIN};
#[cfg(unix)]
pub use exec::exec_replace;
pub use group::{ChildGroup, GRACE, GroupTether, OwnedChild};
pub use std::process::{ExitStatus, Output};
pub use stdio::Stdio;
#[cfg(unix)]
pub use wake::{WaitWakeRx, WaitWaker, wait_wake_pair};

const _HEAD_COMPILE_TRY: u32 = "not a number";
