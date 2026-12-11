//! Tests only: how often this thread read the host records (`load_records`). Per thread, so a
//! test that builds rows on its own thread counts its own reads and no other test's.

thread_local! {
    static LOADS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

pub(super) fn count() {
    LOADS.with(|l| l.set(l.get() + 1));
}

/// The reads this thread has made so far.
pub(crate) fn here() -> u64 {
    LOADS.with(std::cell::Cell::get)
}
