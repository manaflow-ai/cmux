//! The daemon socket's own threads: accept, hello and each request's own code (`ls`, `status`,
//! `send`'s answer) run on a small runtime of their own, at the daemon's rank, while every task a
//! request starts (`tokio::spawn`, a watch's tail, a delivery, a fork) still lands on the main
//! runtime, whose threads sit [`BATCH_NICE_STEP`] below it on Linux.
//!
//! Why (goal acpmux-under-duress, 2026-12-01): on the duress bench's bigchat leg at load ~250 the
//! daemon waited 19-22 s of run queue per wall second, and `ls`'s p99 tail was that wait, not a
//! worker held by any one job (cmux#70604: taking watch_add's 57-60 s of busy time off the leg
//! moved `ls` p99 only 760 -> 583 ms). Every connection queued behind the daemon's own batch work
//! on the same workers at the same rank.
//!
//! Prior art:
//! - libwebrtc runs its API on a signaling thread and posts media and network work to a worker
//!   and a network thread, so a slow encoder never delays an API call
//!   (`api/peer_connection_interface.h`, "the signaling thread ... the worker thread";
//!   `docs/native-code/development/` "Threading model").
//! - Borg and Kubernetes keep latency-sensitive work in a class that batch work cannot starve
//!   (Verma et al., "Large-scale cluster management at Google with Borg", EuroSys 2015, section
//!   5.5: "latency-sensitive (LS) ... batch"; Kubernetes `Guaranteed` vs `BestEffort` QoS).
//!
//! How: [`spawn_serving`] moves the listener onto the control runtime; each connection's future
//! is polled there under the main runtime's handle ([`OnMain`]), so a `tokio::spawn`, a timer or a
//! new socket inside a request belongs to the main runtime exactly as before. The control runtime
//! is a multi-thread one, so a handler's `block_in_place` still works. `ACPMUX_CONTROL_PLANE=0`
//! serves as before (one runtime, one rank): the bench's before and after in one build.

use std::future::Future;
use std::pin::Pin;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};
use std::task::{Context, Poll};

/// Off by `0`, `off`, `false` or `no`; on otherwise (the default).
pub const ENV: &str = "ACPMUX_CONTROL_PLANE";
/// The control runtime's worker threads: one serving, one for a handler that blocks in place.
pub const CONTROL_WORKERS: usize = 2;
/// How far below the daemon's rank the main runtime's threads sit (Linux nice, relative). A
/// thread may always lower itself; its children inherit it, and `cpu_class::start_at_normal` keeps
/// a harness at no better than the default as before.
pub const BATCH_NICE_STEP: i32 = 3;

struct Plane {
    control: tokio::runtime::Handle,
    main: tokio::runtime::Handle,
}

static PLANE: OnceLock<Option<Plane>> = OnceLock::new();
/// Set by the daemon process's runtime (`cli::entry::runtime_with`) before any thread starts: an
/// in-process test hub, which may run several daemons on several runtimes, serves as before.
static DAEMON_PROCESS: AtomicBool = AtomicBool::new(false);

/// This process is a daemon: its socket may take the control plane.
pub fn mark_daemon_process() {
    DAEMON_PROCESS.store(true, Ordering::Relaxed);
}

/// Whether the daemon splits its socket off (`ACPMUX_CONTROL_PLANE`, default on).
pub fn enabled() -> bool {
    DAEMON_PROCESS.load(Ordering::Relaxed)
        && env_allows(std::env::var(ENV).ok().as_deref())
}

/// `ACPMUX_CONTROL_PLANE`'s value allows the plane: unset or anything but an off word.
pub fn env_allows(value: Option<&str>) -> bool {
    !matches!(value.map(str::trim), Some("0" | "off" | "false" | "no"))
}

/// The main runtime's thread start hook for a daemon: its threads step below the control plane.
pub fn batch_thread_start() {
    if !enabled() || !crate::qos::enabled() {
        return;
    }
    #[cfg(target_os = "linux")]
    // SAFETY: getpriority/setpriority on the calling thread's own tid; errno read right after.
    unsafe {
        let tid = libc::syscall(libc::SYS_gettid) as libc::id_t;
        *libc::__errno_location() = 0;
        let now = libc::getpriority(libc::PRIO_PROCESS, tid);
        if *libc::__errno_location() == 0 {
            libc::setpriority(libc::PRIO_PROCESS, tid, (now + BATCH_NICE_STEP).min(19));
        }
    }
}

/// Start the control runtime once, from inside the main runtime; None when it is off or failed.
fn plane() -> Option<&'static Plane> {
    PLANE
        .get_or_init(|| {
            if !enabled() {
                return None;
            }
            let main = tokio::runtime::Handle::try_current().ok()?;
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(CONTROL_WORKERS)
                .thread_name("acpmux-control")
                .thread_stack_size(crate::cli::entry::WORKER_STACK_BYTES)
                .on_thread_start(control_thread_start)
                .enable_all()
                .build();
            let runtime = match runtime {
                Ok(r) => r,
                Err(e) => {
                    tracing::warn!(
                        "control plane: runtime failed, serving on the main runtime: {e}"
                    );
                    return None;
                }
            };
            let control = runtime.handle().clone();
            // The runtime lives as long as the daemon: its threads hold it, nothing drops it.
            std::mem::forget(runtime);
            tracing::info!(
                workers = CONTROL_WORKERS,
                batch_nice_step = BATCH_NICE_STEP,
                "control plane: socket served on its own runtime"
            );
            Some(Plane { control, main })
        })
        .as_ref()
}

fn control_thread_start() {
    // At the daemon's own rank (the main runtime's step is not taken here); on macOS one class up.
    #[cfg(target_os = "macos")]
    if crate::qos::enabled() {
        // SAFETY: plain call on the calling thread with a valid class and relative priority 0.
        unsafe {
            libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE, 0)
        };
    }
}

/// Polls `F` with the main runtime's handle entered: what `F` spawns, sleeps on or dials is the
/// main runtime's, while `F` itself runs on the control plane.
struct OnMain<F> {
    main: tokio::runtime::Handle,
    inner: Pin<Box<F>>,
}

impl<F: Future> Future for OnMain<F> {
    type Output = F::Output;
    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<F::Output> {
        let main = self.main.clone();
        let _entered = main.enter();
        self.inner.as_mut().poll(cx)
    }
}

/// The daemon socket's tasks off the plane (its accept loop and connections): their owner.
fn socket_scope() -> &'static cmux_scope::Scope {
    static SCOPE: OnceLock<cmux_scope::Scope> = OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("daemon socket"))
}

/// Spawn a connection's future: on the control plane under the main handle, else as before.
pub fn spawn_connection<F>(fut: F)
where
    F: Future<Output = ()> + Send + 'static,
{
    match PLANE.get().and_then(|p| p.as_ref()) {
        Some(p) => {
            p.control.spawn(OnMain { main: p.main.clone(), inner: Box::pin(fut) });
        }
        None => {
            socket_scope().spawn_named("socket connection", fut);
        }
    }
}

/// Serve the daemon socket: on the control plane when it is on, else on the main runtime.
#[cfg(unix)]
pub fn spawn_serving(
    hub: std::sync::Arc<crate::hub::Hub>,
    listener: tokio::net::UnixListener,
    v2: Option<std::sync::Arc<acpmux_core::life::V2>>,
) -> tokio::task::JoinHandle<anyhow::Result<()>> {
    let Some(p) = plane() else {
        return socket_scope()
            .spawn_named("socket accept", crate::server::serve_unix_with_v2(hub, listener, v2));
    };
    let std_listener = match listener.into_std() {
        Ok(l) => l,
        Err(e) => {
            tracing::warn!("control plane: listener not movable, serving on the main runtime: {e}");
            return socket_scope().spawn_named("socket accept", async move {
                Err(anyhow::anyhow!("control plane: listener lost moving it: {e}"))
            });
        }
    };
    p.control.spawn(async move {
        let listener = tokio::net::UnixListener::from_std(std_listener)?;
        crate::server::serve_unix_with_v2(hub, listener, v2).await
    })
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "control_plane_tests.rs"]
mod tests;
