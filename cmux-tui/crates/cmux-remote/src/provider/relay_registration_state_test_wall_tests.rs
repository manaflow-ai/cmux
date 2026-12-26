use std::cell::Cell;
use std::sync::LazyLock;
use std::time::Duration;

use tokio::sync::watch;

/// The runtime's clock and the true one when this thread's wall clock began to follow the former.
type Follow = (tokio::time::Instant, std::time::Instant);
thread_local!(static FOLLOW: Cell<Option<Follow>> = const { Cell::new(None) });
/// A wall clock that follows a slower one falls behind the true time; it starts this far ahead, as
/// [`ahead`] is never negative.
const FOLLOW_LEAD: Duration = Duration::from_secs(86_400);

thread_local!(static AHEAD: Cell<Duration> = const { Cell::new(Duration::ZERO) });

static JUMP_NOTIFY: LazyLock<watch::Sender<u64>> = LazyLock::new(|| watch::channel(0).0);

/// Moves this thread's wall clock `by` forward; the monotonic clock stays.
pub(crate) fn jump(by: Duration) {
    AHEAD.with(|a| a.set(a.get() + by));
    JUMP_NOTIFY.send_modify(|epoch| *epoch = epoch.wrapping_add(1));
}

pub(crate) fn ahead() -> Duration {
    let followed = FOLLOW.with(Cell::get).map_or(Duration::ZERO, |(mono, real)| {
        (FOLLOW_LEAD + mono.elapsed()).saturating_sub(real.elapsed())
    });
    AHEAD.with(Cell::get) + followed
}

pub(crate) fn subscribe() -> watch::Receiver<u64> {
    JUMP_NOTIFY.subscribe()
}

/// This thread's wall clock moves with the runtime's paused clock from now on (and with [`jump`]):
/// a slow machine is no VM that was frozen.
pub(crate) fn follow_clock() {
    FOLLOW.with(|f| f.set(Some((tokio::time::Instant::now(), std::time::Instant::now()))));
}

/// Waits `real` time, whatever the runtime's clock does.
pub(crate) async fn real_nap(real: Duration) {
    tokio::task::spawn_blocking(move || std::thread::sleep(real)).await.unwrap();
}

/// How long a [`StillClock`] stands still at most, in real time: then its test's bounds run out as
/// they would without it, and a test that waits for something that never comes fails.
const STILL_AT_MOST: Duration = Duration::from_secs(60);

/// The runtime's clock and this thread's wall clock stand still while real connections work, so no
/// bound runs out on a slow machine; only [`StillClock::pass`] moves them.
pub(crate) struct StillClock {
    _until_dropped: std::sync::mpsc::Sender<()>,
}

impl StillClock {
    /// On a `current_thread` runtime. A paused clock moves by itself once every task waits, but not
    /// while a blocking task runs: one runs until the drop.
    pub(crate) fn start() -> Self {
        tokio::time::pause();
        follow_clock();
        let (until_dropped, dropped) = std::sync::mpsc::channel::<()>();
        tokio::task::spawn_blocking(move || {
            let _ = dropped.recv_timeout(STILL_AT_MOST);
        });
        Self { _until_dropped: until_dropped }
    }

    /// Both clocks move `by`; whoever that woke has some real time to act.
    pub(crate) async fn pass(&self, by: Duration) {
        tokio::time::advance(by).await;
        real_nap(Duration::from_millis(10)).await;
    }
}

impl Drop for StillClock {
    fn drop(&mut self) {
        FOLLOW.with(|f| f.set(None));
    }
}
