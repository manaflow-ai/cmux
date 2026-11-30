use super::*;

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

#[tokio::test]
async fn enter_closes_every_pool_and_wakes_every_waiter() {
    let pool = std::sync::Arc::new(Pool(Default::default()));
    register(std::sync::Arc::downgrade(&pool) as Weak<dyn Quiets>);
    let waiter = tokio::spawn(entered());
    assert!(enter() >= 1);
    assert!(quiet());
    tokio::time::timeout(S(1), waiter).await.unwrap().unwrap();
    assert_eq!(pool.0.load(std::sync::atomic::Ordering::SeqCst), 1);
    // The bound passed: the next look ends the quiet.
    *state().since.lock().unwrap() = Instant::now().checked_sub(QUIET_BOUND);
    tokio::time::timeout(S(5), awake()).await.unwrap();
    assert!(!quiet());
}
