//! What keeps this daemon's own outbound hub links quiet across a VM pause: Freestyle resumes a
//! paused VM on any inbound packet, and while the guest is frozen only the far side can send. The
//! mesh relay's inbox long-poll (`server/mesh_relay.rs`, 25 s) left in flight at the pause was
//! answered by the hub mid-pause, and the hub's pooled keep-alive connections closed from the far
//! end mid-pause: each answer woke the VM. On 2026-11-29 the resume-intact probe's `wake_sockets`
//! watcher (cmuxterm-hq run 46233666118) named the waking sockets: acpmux's own connections to
//! the hub at [2606:4700:3035::ac43:c74f]:443, data received 4 to 20 ms before each wake, and the
//! guest woke at 04:59Z and ran 1542 s inside its pause.
//!
//! `_acpmux/watchdog_hold` (run on the guest just before the VM pauses, `daemon_pause.rs`) calls
//! [`enter`]: every loop that keeps a hub call open drops it and starts no other until [`awake`],
//! and every registered client pool ([`Quiets`]) closes its idle connections, so nothing is open
//! for the far side to answer on. The quiet ends once a thread of its own sees the machine
//! resumed (a clock gap past [`RESUME_SLACK`] across a [`LOOK`] wait, the watchdog hold's rule),
//! or after [`QUIET_BOUND`] with no gap (a pause the platform asked for but never made).
//!
//! Leo: "a paused machine comes back exactly as it was, with the agent, dev server and shell all
//! intact."

use std::sync::{Mutex, OnceLock, Weak};
use std::time::{Duration, Instant, SystemTime};

use tokio::sync::watch;

/// How long a quiet lasts with no resume seen: a hold the platform made with no pause after it
/// (a pause call that failed, then its retry, cmux-platform#2584) leaves the inbox unpolled no
/// longer than this.
pub(crate) const QUIET_BOUND: Duration = Duration::from_secs(5 * 60);
/// How often the quiet's thread reads the clocks.
pub(crate) const LOOK: Duration = Duration::from_secs(1);
/// A clock gap this long across one [`LOOK`] is a resume.
pub(crate) const RESUME_SLACK: Duration = Duration::from_secs(5);
/// How long [`enter`]'s caller waits for the closes to leave before the pause.
pub(crate) const CLOSE_SETTLE: Duration = Duration::from_millis(500);

/// A pool of outbound connections that closes them all for a pause, and opens new ones on its
/// next call.
pub(crate) trait Quiets: Send + Sync {
    fn quiet(&self);
}

struct State {
    quiet: watch::Sender<bool>,
    since: Mutex<Option<tokio::time::Instant>>,
    pools: Mutex<Vec<Weak<dyn Quiets>>>,
}

fn state() -> &'static State {
    // test-hook-allow: holds no hook; the daemon's registry of hub clients (QuietClient) a VM pause
    // quiets, each registered by its own HttpHub and dropped with it (Weak)
    static STATE: OnceLock<State> = OnceLock::new();
    STATE.get_or_init(|| State {
        quiet: watch::channel(false).0,
        since: Mutex::new(None),
        pools: Mutex::new(Vec::new()),
    })
}

/// Registers `pool` to close its connections at each [`enter`].
pub(crate) fn register(pool: Weak<dyn Quiets>) {
    let mut pools = state().pools.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    pools.retain(|pool| pool.strong_count() > 0);
    pools.push(pool);
}

/// The machine is about to pause: every quiet loop drops its open call, and every registered pool
/// closes its connections. How many pools closed. An enter while quiet starts its bound again.
pub(crate) fn enter() -> usize {
    // The quiet is the whole process's: a test that entered it beside others made their kept
    // circuits skip reopens and their pre-mint wait for a resume (seven hub carrier tests failed
    // only in the full parallel run). Such a test runs in a process of its own ([`tests::isolated`]).
    #[cfg(test)]
    assert!(
        std::env::var_os(ISOLATED).is_some(),
        "pause_quiet::enter quiets the whole test process: run the test in a process of its own (pause_quiet::tests::isolated)"
    );
    let state = state();
    *state.since.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
        Some(tokio::time::Instant::now());
    let was = state.quiet.send_replace(true);
    let pools: Vec<_> = {
        let mut pools = state.pools.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        pools.retain(|pool| pool.strong_count() > 0);
        pools.iter().filter_map(Weak::upgrade).collect()
    };
    for pool in &pools {
        pool.quiet();
    }
    if !was {
        let spawned = std::thread::Builder::new().name("pause-quiet".into()).spawn(watch_resume);
        if spawned.is_err() {
            // No thread to see the resume: never stay quiet unbounded.
            state.quiet.send_replace(false);
        }
    }
    tracing::info!(pools = pools.len(), "pause quiet: hub links quiet until the machine resumes");
    pools.len()
}

/// The one test a child process runs ([`tests::isolated`]): its full name.
#[cfg(test)]
const ISOLATED: &str = "ACPMUX_PAUSE_QUIET_TEST";

/// Whether the machine is pausing (between [`enter`] and its resume).
pub(crate) fn quiet() -> bool {
    *state().quiet.borrow()
}

#[cfg(all(test, any(feature = "hub-carrier", acpmux_tests_rest)))]
pub(crate) fn end_for_test() {
    let state = state();
    *state.since.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
    state.quiet.send_replace(false);
}

/// Waits until [`enter`].
pub(crate) async fn entered() {
    let mut quiet = state().quiet.subscribe();
    let _ = quiet.wait_for(|quiet| *quiet).await;
}

/// Waits until the machine resumed (at once when it is not quiet).
pub(crate) async fn awake() {
    let mut quiet = state().quiet.subscribe();
    let _ = quiet.wait_for(|quiet| !*quiet).await;
}

/// `call`'s answer, asked only while the machine is awake: a pause drops the open call, and it is
/// asked again after. Only for a call that may be asked twice.
pub(crate) async fn while_awake<T, F: std::future::Future<Output = T>>(call: impl Fn() -> F) -> T {
    loop {
        awake().await;
        tokio::select! {
            () = entered() => {}
            answer = call() => return answer,
        }
    }
}

/// How long after the announcement a report the hub reads as "still here" waits for the pause. The
/// platform pauses within 35 s of it at the slowest; a machine it never paused must be heard again
/// before the hub gives it up.
pub(crate) const REPORT_HELD: Duration = Duration::from_secs(60);

/// Waits out a pause, at most until [`REPORT_HELD`] after its announcement.
async fn report_may_go() {
    let since = *state().since.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let left = REPORT_HELD.saturating_sub(since.map_or(REPORT_HELD, |since| since.elapsed()));
    tokio::select! {
        () = awake() => {}
        () = tokio::time::sleep(left), if quiet() => {}
    }
}

/// `call`'s answer, for a report that must not stop for good: as [`while_awake`], and asked again
/// [`REPORT_HELD`] after an announcement no pause followed. Every announcement drops it, also one
/// made while the machine still waits for the pause of the last.
pub(crate) async fn report<T, F: std::future::Future<Output = T>>(call: impl Fn() -> F) -> T {
    loop {
        let mut quiet = state().quiet.subscribe();
        report_may_go().await;
        if quiet.has_changed().unwrap_or(false) && *quiet.borrow_and_update() {
            continue;
        }
        let announced =
            async { while quiet.changed().await.is_ok() && !*quiet.borrow_and_update() {} };
        tokio::select! {
            () = announced => {}
            answer = call() => return answer,
        }
    }
}

/// The time to the next [`report`]: `wait`, or as soon as the machine is back from a pause.
pub(crate) async fn until_next_report(wait: Duration) {
    let pause = async {
        if !quiet() {
            entered().await;
            report_may_go().await;
        } else {
            awake().await;
        }
    };
    tokio::select! {
        () = tokio::time::sleep(wait) => {}
        () = pause => {}
    }
}

/// Waits out a pause: true once the machine is awake (at once when not quiet), false when
/// `ended` ends first (a loop stopping).
pub(crate) async fn awake_or(ended: impl std::future::Future<Output = ()>) -> bool {
    if !quiet() {
        return true;
    }
    tokio::select! {
        () = awake() => true,
        () = ended => false,
    }
}

/// Whether the quiet goes on after one wait planned as `planned` that took `mono` on the
/// monotonic clock and `wall` on the wall clock, `held` since [`enter`].
pub(crate) fn still_quiet(
    planned: Duration,
    mono: Duration,
    wall: Duration,
    held: Duration,
) -> bool {
    let gap = mono.saturating_sub(planned).max(wall.saturating_sub(mono));
    gap < RESUME_SLACK && held < QUIET_BOUND
}

fn watch_resume() {
    let state = state();
    loop {
        let (mono, wall) = (Instant::now(), SystemTime::now());
        std::thread::sleep(LOOK);
        let since = *state.since.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let held = since.map_or(QUIET_BOUND, |since| since.elapsed());
        let took = mono.elapsed();
        let wall = SystemTime::now().duration_since(wall).unwrap_or_default();
        if !still_quiet(LOOK, took, wall, held) {
            *state.since.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
            state.quiet.send_replace(false);
            tracing::info!(
                held_s = held.as_secs(),
                "pause quiet: the machine resumed; hub links on"
            );
            return;
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
pub(crate) mod tests {
    use super::*;

    /// Runs `body` in a process of its own, the test binary filtered to that one test, on a
    /// current-thread runtime: [`enter`] quiets the whole process, and every other test's kept
    /// circuits, reopens and pre-mint would see the machine pausing. `module` is the caller's
    /// `module_path!()`, `name` its test function.
    pub(crate) fn isolated<F: std::future::Future<Output = ()>>(
        module: &str,
        name: &str,
        body: impl FnOnce() -> F,
    ) {
        let module = module.split_once("::").map_or("", |(_, rest)| rest);
        let full = format!("{module}::{name}");
        if std::env::var(ISOLATED).ok().as_deref() == Some(full.as_str()) {
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap()
                .block_on(body());
            return;
        }
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args([full.as_str(), "--exact", "--nocapture", "--test-threads=1"])
            .env(ISOLATED, &full)
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert!(
            out.status.success()
                && stdout.contains("running 1 test")
                && stdout.contains("1 passed"),
            "{full}: {stdout}\n{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    const S: fn(u64) -> Duration = Duration::from_secs;

    #[test]
    fn a_clock_gap_or_the_bound_ends_the_quiet() {
        // A plain tick: quiet goes on.
        assert!(still_quiet(LOOK, LOOK, LOOK, S(30)));
        // A pause the monotonic clock counts (the 2026-11-27 provider).
        assert!(!still_quiet(LOOK, S(1542), S(1542), S(1543)));
        // A pause only the wall clock counts.
        assert!(!still_quiet(LOOK, LOOK, S(600), S(2)));
        // No resume seen: the bound ends it.
        assert!(!still_quiet(LOOK, LOOK, LOOK, QUIET_BOUND));
        // A wall clock set back is no resume.
        assert!(still_quiet(LOOK, LOOK, Duration::ZERO, S(2)));
    }

    struct Pool(std::sync::atomic::AtomicUsize);
    impl Quiets for Pool {
        fn quiet(&self) {
            self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
    }

    #[test]
    fn enter_closes_every_pool_and_wakes_every_waiter() {
        isolated(module_path!(), "enter_closes_every_pool_and_wakes_every_waiter", entered_body);
    }

    async fn entered_body() {
        let pool = std::sync::Arc::new(Pool(Default::default()));
        register(std::sync::Arc::downgrade(&pool) as Weak<dyn Quiets>);
        let waiter = tokio::spawn(entered());
        assert!(enter() >= 1);
        assert!(quiet());
        tokio::time::timeout(S(1), waiter).await.unwrap().unwrap();
        assert_eq!(pool.0.load(std::sync::atomic::Ordering::SeqCst), 1);
        // The bound passed: the next look ends the quiet.
        *state().since.lock().unwrap() = tokio::time::Instant::now().checked_sub(QUIET_BOUND);
        tokio::time::timeout(S(5), awake()).await.unwrap();
        assert!(!quiet());
    }

    /// A loop as the capacity report's, on virtual time: when each report went. The first
    /// `held_open` of them are never answered.
    fn reports(
        held_open: usize,
    ) -> (tokio::sync::mpsc::UnboundedReceiver<tokio::time::Instant>, tokio::task::JoinHandle<()>)
    {
        tokio::time::pause();
        let (sent, went) = tokio::sync::mpsc::unbounded_channel();
        let asked = std::sync::atomic::AtomicUsize::new(0);
        let loops = tokio::spawn(async move {
            loop {
                report(|| async {
                    sent.send(tokio::time::Instant::now()).unwrap();
                    if asked.fetch_add(1, std::sync::atomic::Ordering::SeqCst) < held_open {
                        std::future::pending::<()>().await;
                    }
                })
                .await;
                until_next_report(S(40)).await;
            }
        });
        (went, loops)
    }

    #[test]
    fn a_report_goes_again_when_no_pause_follows() {
        isolated(
            module_path!(),
            "a_report_goes_again_when_no_pause_follows",
            a_report_goes_again_when_no_pause_follows_body,
        );
    }

    async fn a_report_goes_again_when_no_pause_follows_body() {
        let (mut went, loops) = reports(0);
        let start = went.recv().await.unwrap();
        // Announced 39 s after a report: the worst case for the hub.
        tokio::time::sleep(S(39)).await;
        enter();
        let next = went.recv().await.unwrap() - start;
        assert!(next >= S(98) && next < S(101), "a report {next:?} after the last");
        // Still announced: it keeps its pace.
        let after = went.recv().await.unwrap() - start - next;
        assert_eq!(after.as_secs(), 40, "the one after it");
        loops.abort();
    }

    #[test]
    fn a_second_announcement_drops_the_report_too() {
        isolated(
            module_path!(),
            "a_second_announcement_drops_the_report_too",
            a_second_announcement_drops_the_report_too_body,
        );
    }

    async fn a_second_announcement_drops_the_report_too_body() {
        // No pause followed the first announcement: a report goes 60 s after it, and is open when
        // the platform tries again.
        let (mut went, loops) = reports(1);
        enter();
        went.recv().await.unwrap();
        tokio::time::sleep(S(1)).await;
        enter();
        let again = tokio::time::Instant::now();
        let next = tokio::time::timeout(S(300), went.recv()).await.expect("never asked again");
        assert_eq!(
            (next.unwrap() - again).as_secs(),
            60,
            "dropped, and asked again after a hold of its own"
        );
        loops.abort();
    }

    #[test]
    fn a_report_goes_as_soon_as_the_machine_is_back() {
        isolated(
            module_path!(),
            "a_report_goes_as_soon_as_the_machine_is_back",
            a_report_goes_as_soon_as_the_machine_is_back_body,
        );
    }

    async fn a_report_goes_as_soon_as_the_machine_is_back_body() {
        // The first report is open at the announcement, the second waits its turn at the next one.
        let (mut went, loops) = reports(1);
        went.recv().await.unwrap();
        for _ in 0..2 {
            enter();
            tokio::time::sleep(S(5)).await;
            assert!(went.try_recv().is_err(), "a report between the announcement and the pause");
            let back = tokio::time::Instant::now();
            end_for_test();
            assert_eq!((went.recv().await.unwrap() - back).as_secs(), 0, "at once when it is back");
            tokio::time::sleep(S(1)).await;
        }
        loops.abort();
    }

    #[test]
    fn a_pause_drops_a_repeated_call_and_none_starts_before_the_resume() {
        isolated(
            module_path!(),
            "a_pause_drops_a_repeated_call_and_none_starts_before_the_resume",
            a_pause_drops_a_repeated_call_and_none_starts_before_the_resume_body,
        );
    }

    async fn a_pause_drops_a_repeated_call_and_none_starts_before_the_resume_body() {
        use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
        let (asked, open) = (AtomicUsize::new(0), AtomicUsize::new(0));
        struct Open<'a>(&'a AtomicUsize);
        impl Drop for Open<'_> {
            fn drop(&mut self) {
                self.0.fetch_sub(1, SeqCst);
            }
        }
        // The first call is never answered; the one after the resume is.
        let call = while_awake(|| async {
            open.fetch_add(1, SeqCst);
            let _open = Open(&open);
            if asked.fetch_add(1, SeqCst) == 0 {
                std::future::pending::<()>().await;
            }
            7
        });
        let pause = async {
            tokio::task::yield_now().await;
            assert_eq!((asked.load(SeqCst), open.load(SeqCst)), (1, 1));
            enter();
            tokio::time::sleep(Duration::from_millis(50)).await;
            assert_eq!((asked.load(SeqCst), open.load(SeqCst)), (1, 0), "open or asked again");
            end_for_test();
        };
        let (answer, ()) = tokio::join!(call, pause);
        assert_eq!((answer, asked.load(SeqCst)), (7, 2));
    }
}
