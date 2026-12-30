use std::cell::Cell;
use std::sync::LazyLock;
use std::time::Duration;

use tokio::sync::watch;

thread_local!(static AHEAD: Cell<Duration> = const { Cell::new(Duration::ZERO) });

static JUMP_NOTIFY: LazyLock<watch::Sender<u64>> = LazyLock::new(|| watch::channel(0).0);

/// Moves this thread's wall clock `by` forward; the monotonic clock stays.
pub(crate) fn jump(by: Duration) {
    AHEAD.with(|a| a.set(a.get() + by));
    JUMP_NOTIFY.send_modify(|epoch| *epoch = epoch.wrapping_add(1));
}

pub(crate) fn ahead() -> Duration {
    AHEAD.with(Cell::get)
}

pub(crate) fn subscribe() -> watch::Receiver<u64> {
    JUMP_NOTIFY.subscribe()
}
