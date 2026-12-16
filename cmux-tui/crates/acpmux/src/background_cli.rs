//! One budget for every agent CLI the daemon starts when nobody asked: the harness check's
//! `--version` and sign-in runs, the live model lists (`codex app-server`, `claude`), the ACP
//! model probes (`opencode acp`, `gemini`) and auto-update's updaters.
//!
//! Each of those had its own pool (two probe slots, a check pool of up to 4, auto-update one at a
//! time), so a daemon's start could run six node or bun CLIs at once, each several threads: a
//! fresh 8-CPU Cloud machine nobody had typed into held a load of 21.5 for its first ~90 s, its
//! `acpmux daemon` children at 325% of a core. They now share [`GATE`]: [`budget`] of them at a
//! time, in the order they asked, each at the agent tier's nice from its exec
//! ([`lower_at_exec_std`], [`lower_at_exec_tokio`]; the ACP probes keep `CpuClass::Background`).
//!
//! Work a person waits on never queues here: [`Asker::Person`] takes no slot, and a background
//! run a person then waits on (a check or an update already holding its lock) stops queueing
//! once [`PersonWaits`] counts a waiter ([`Gate::slot_unless`]). A slot frees when the run before
//! it ends; an ACP model probe gives its slot back sooner, after [`STARTUP_WINDOW`]
//! ([`hold_for_startup`]): past its start a probe that has not answered waits on the network, and
//! one that hung to its 60 s bound kept every probe queued behind it waiting too (about 25
//! harnesses at a launch, four of them hanging: Antigravity's list came 7 minutes late).

use std::sync::LazyLock;

/// Who a CLI start is for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Asker {
    /// Nobody waits on it (daemon start, a scheduled refresh, auto-update): one of [`GATE`]'s
    /// slots, at background priority.
    Background,
    /// A person waits on it (a health view they opened, Refresh models, Update Everything):
    /// no slot, normal priority.
    Person,
}

/// How many background CLIs run at once on a machine with `cores` CPUs: one below 16, two from
/// 16. One alone took about three cores of an 8-CPU machine at its start, so one keeps most of
/// a small machine for the person's own first commands, and every list still arrives.
pub fn budget_for(cores: usize) -> usize {
    (cores / 8).clamp(1, 2)
}

/// [`budget_for`] this machine.
pub fn budget() -> usize {
    budget_for(std::thread::available_parallelism().map_or(1, std::num::NonZeroUsize::get))
}

/// The daemon's one gate.
pub static GATE: LazyLock<Gate> = LazyLock::new(|| Gate::new(budget()));

/// A budget of background CLI starts, handed out in the order they asked (tokio's semaphore
/// is fair).
pub struct Gate {
    slots: tokio::sync::Semaphore,
}

impl Gate {
    pub fn new(budget: usize) -> Self {
        Self { slots: tokio::sync::Semaphore::new(budget.max(1)) }
    }

    /// A slot for a `Background` start, held until it ends; None (no wait) for a `Person`'s.
    pub async fn slot(&self, asker: Asker) -> Option<tokio::sync::SemaphorePermit<'_>> {
        match asker {
            Asker::Person => None,
            // The gate is never closed; were it, the start still runs, without a slot.
            Asker::Background => self.slots.acquire().await.ok(),
        }
    }

    /// [`Gate::slot`] for a background start that a person may come to wait on: it stops
    /// queueing (and runs without a slot) as soon as `person` counts a waiter.
    pub async fn slot_unless(
        &self,
        asker: Asker,
        person: &PersonWaits,
    ) -> Option<tokio::sync::SemaphorePermit<'_>> {
        if asker == Asker::Person {
            return None;
        }
        tokio::select! {
            biased;
            () = person.arrived() => None,
            slot = self.slots.acquire() => slot.ok(),
        }
    }
}

/// How long a run under [`hold_for_startup`] keeps its slot at most: an agent CLI's busy start
/// (node or bun loading, its first config and auth reads) is over within a few seconds, and
/// Antigravity's `agy acp` answers its whole probe in about 11 s.
pub const STARTUP_WINDOW: std::time::Duration = std::time::Duration::from_secs(10);

/// Runs `run` holding `slot` until it ends or `window` passes, whichever is first; then it goes
/// on without the slot, so the next queued start begins. `None` (a person's run) runs as it is.
/// A run dropped early (its caller's own bound) drops the slot with it.
pub async fn hold_for_startup<F: std::future::Future>(
    slot: Option<tokio::sync::SemaphorePermit<'_>>,
    window: std::time::Duration,
    run: F,
) -> F::Output {
    let Some(slot) = slot else {
        return run.await;
    };
    tokio::pin!(run);
    tokio::select! {
        biased;
        out = &mut run => out,
        () = tokio::time::sleep(window) => {
            drop(slot);
            run.await
        }
    }
}

/// How many people wait on a run that may be a background one (a check behind the check lock,
/// an update behind the update lock).
#[derive(Debug)]
pub struct PersonWaits(tokio::sync::watch::Sender<usize>);

impl Default for PersonWaits {
    fn default() -> Self {
        Self(tokio::sync::watch::Sender::new(0))
    }
}

impl PersonWaits {
    /// A person waits from now until the guard drops.
    pub fn wait(&self) -> PersonWaiting<'_> {
        self.0.send_modify(|n| *n += 1);
        PersonWaiting(self)
    }

    /// Resolves once anyone waits.
    pub async fn arrived(&self) {
        let mut seen = self.0.subscribe();
        let _ = seen.wait_for(|n| *n > 0).await;
    }
}

/// A person's wait ([`PersonWaits::wait`]).
pub struct PersonWaiting<'a>(&'a PersonWaits);

impl Drop for PersonWaiting<'_> {
    fn drop(&mut self) {
        self.0.0.send_modify(|n| *n = n.saturating_sub(1));
    }
}

thread_local! {
    static BACKGROUND_THREAD: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Runs `f` with the CLIs this thread starts marked background (a blocking pool job of a
/// background check or update; `on_background_thread`).
pub fn on_this_thread<T>(asker: Asker, f: impl FnOnce() -> T) -> T {
    struct Reset(bool);
    impl Drop for Reset {
        fn drop(&mut self) {
            BACKGROUND_THREAD.with(|c| c.set(self.0));
        }
    }
    let _reset = Reset(BACKGROUND_THREAD.with(|c| c.replace(asker == Asker::Background)));
    f()
}

/// Whether this thread runs a background job (`on_this_thread`).
pub fn on_background_thread() -> bool {
    BACKGROUND_THREAD.with(std::cell::Cell::get)
}

/// The child of `cmd` starts at the agent tier's nice (`qos::AGENT_NICE`, never raising one
/// already lower), unless `ACPMUX_QOS=off`. Set before its exec, so every thread and process
/// it starts inherits it.
pub fn lower_at_exec_std(cmd: &mut std::process::Command) {
    #[cfg(unix)]
    if crate::qos::enabled() {
        // SAFETY: the hook runs in the child between fork and exec and makes one getpriority(2)
        // and at most one setpriority(2) call on itself: no allocation, no lock,
        // async-signal-safe. It never fails the spawn.
        unsafe {
            std::os::unix::process::CommandExt::pre_exec(cmd, || {
                lower_self();
                Ok(())
            });
        }
    }
    #[cfg(not(unix))]
    let _ = cmd;
}

/// [`lower_at_exec_std`] for a tokio command.
pub fn lower_at_exec_tokio(cmd: &mut tokio::process::Command) {
    #[cfg(unix)]
    if crate::qos::enabled() {
        // SAFETY: as in `lower_at_exec_std`.
        unsafe {
            cmd.pre_exec(|| {
                lower_self();
                Ok(())
            });
        }
    }
    #[cfg(not(unix))]
    let _ = cmd;
}

/// This process (the forked child, its only thread) at `qos::AGENT_NICE` when it runs above it.
#[cfg(unix)]
fn lower_self() {
    // SAFETY: plain syscalls on the caller itself. `getpriority` answers -1 for an error too;
    // then the set below is at worst a lowering, which never needs a privilege.
    unsafe {
        let now = libc::getpriority(libc::PRIO_PROCESS, 0);
        if now < crate::qos::AGENT_NICE {
            libc::setpriority(libc::PRIO_PROCESS, 0, crate::qos::AGENT_NICE);
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "background_cli_tests.rs"]
mod tests;
