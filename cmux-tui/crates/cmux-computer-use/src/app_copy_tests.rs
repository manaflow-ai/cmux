use std::sync::Mutex;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

use super::*;

#[derive(Default)]
struct FakeHost {
    next: AtomicU32,
    /// pid -> paused
    paused: Mutex<HashMap<u32, bool>>,
    ended: Mutex<Vec<u32>>,
    dead: Mutex<Vec<u32>>,
}

impl FakeHost {
    fn is_paused(&self, pid: u32) -> bool {
        self.paused.lock().unwrap().get(&pid).copied().unwrap_or(false)
    }
    fn ended(&self) -> Vec<u32> {
        self.ended.lock().unwrap().clone()
    }
}

impl CopyHost for FakeHost {
    fn start(&self, app_id: &str) -> DResult<CopyProc> {
        let n = self.next.fetch_add(1, Ordering::SeqCst) + 100;
        self.paused.lock().unwrap().insert(n, false);
        Ok(CopyProc {
            app: App {
                id: format!("{app_id}.copy{n}"),
                name: "Fake".into(),
                pid: n,
                frontmost: false,
                hidden: false,
            },
            original: app_id.to_string(),
            key: format!("k{n}"),
        })
    }
    fn pause(&self, copy: &CopyProc) -> bool {
        self.paused.lock().unwrap().insert(copy.app.pid, true);
        true
    }
    fn resume(&self, copy: &CopyProc) -> bool {
        self.paused.lock().unwrap().insert(copy.app.pid, false);
        true
    }
    fn alive(&self, copy: &CopyProc) -> bool {
        !self.dead.lock().unwrap().contains(&copy.app.pid)
            && !self.ended.lock().unwrap().contains(&copy.app.pid)
    }
    fn end(&self, copy: &CopyProc) {
        self.paused.lock().unwrap().insert(copy.app.pid, false);
        self.ended.lock().unwrap().push(copy.app.pid);
    }
}

fn quick() -> Bounds {
    Bounds {
        grace: Duration::from_millis(30),
        max_pause: Duration::from_secs(60),
        idle_lease: Duration::from_secs(60),
        tick: Duration::from_millis(10),
    }
}

fn until(mut f: impl FnMut() -> bool) -> bool {
    let end = Instant::now() + Duration::from_secs(5);
    while Instant::now() < end {
        if f() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    false
}

#[test]
fn each_session_gets_its_own_copy_and_reuses_it() {
    let host = Arc::new(FakeHost::default());
    let copies = AppCopies::new(host.clone(), quick());
    let a = copies.lease("a", "com.example.notes").unwrap();
    let b = copies.lease("b", "com.example.notes").unwrap();
    assert_ne!(a.pid, b.pid);
    assert_ne!(a.id, b.id);
    assert_eq!(copies.lease("a", "com.example.notes").unwrap(), a);
    assert_eq!(copies.original_of(&a.id).as_deref(), Some("com.example.notes"));
    assert_eq!(copies.owner_of_pid(b.pid).as_deref(), Some("b"));
    assert!(copies.others_hold_copies("a"));
}

#[test]
fn pauses_after_the_grace_and_resumes_before_the_next_call() {
    let host = Arc::new(FakeHost::default());
    let copies = AppCopies::new(host.clone(), quick());
    let app = copies.lease("s", "com.example.app").unwrap();
    drop(copies.step("s"));
    assert!(until(|| host.is_paused(app.pid)), "paused after the grace");
    let step = copies.step("s");
    assert!(!host.is_paused(app.pid), "resumed before the call runs");
    std::thread::sleep(Duration::from_millis(100));
    assert!(!host.is_paused(app.pid), "never paused while a call runs");
    drop(step);
    assert!(until(|| host.is_paused(app.pid)));
    let stats = copies.stats();
    assert!(stats.pauses >= 2 && stats.resumes >= 1, "{stats:?}");
}

#[test]
fn turn_end_pauses_at_once_and_only_matching_sessions() {
    let host = Arc::new(FakeHost::default());
    let copies = AppCopies::new(host.clone(), Bounds { grace: Duration::from_secs(60), ..quick() });
    let a = copies.lease("terminal:t1:1", "x").unwrap();
    let b = copies.lease("chat-2", "x").unwrap();
    copies.turn_ended("terminal:t1:", true);
    assert!(host.is_paused(a.pid));
    assert!(!host.is_paused(b.pid));
    copies.turn_ended("chat-2", false);
    assert!(host.is_paused(b.pid));
}

#[test]
fn a_pause_past_its_bound_is_resumed() {
    let host = Arc::new(FakeHost::default());
    let copies =
        AppCopies::new(host.clone(), Bounds { max_pause: Duration::from_millis(50), ..quick() });
    let app = copies.lease("s", "x").unwrap();
    copies.turn_ended("s", false);
    assert!(host.is_paused(app.pid));
    assert!(until(|| !host.is_paused(app.pid)), "the watchdog resumed it");
    assert_eq!(copies.stats().forced_resumes, 1);
}

#[test]
fn a_panicking_call_still_rearms_and_never_leaves_it_paused() {
    let host = Arc::new(FakeHost::default());
    let copies = AppCopies::new(host.clone(), quick());
    let app = copies.lease("s", "x").unwrap();
    copies.turn_ended("s", false);
    let c = Arc::clone(&copies);
    let r = std::thread::spawn(move || {
        let _step = c.step("s");
        panic!("the call failed");
    })
    .join();
    assert!(r.is_err());
    assert!(until(|| host.is_paused(app.pid)), "re-armed after the failed call");
    let _step = copies.step("s");
    assert!(!host.is_paused(app.pid));
}

#[test]
fn session_end_idle_lease_and_close_remove_copies() {
    let host = Arc::new(FakeHost::default());
    let copies =
        AppCopies::new(host.clone(), Bounds { idle_lease: Duration::from_millis(80), ..quick() });
    let a = copies.lease("a", "x").unwrap();
    copies.end("a");
    assert_eq!(host.ended(), vec![a.pid]);
    let b = copies.lease("b", "x").unwrap();
    assert!(until(|| host.ended().contains(&b.pid)), "an idle lease ends");
    let c = copies.lease("c", "x").unwrap();
    drop(copies);
    assert!(host.ended().contains(&c.pid), "dropping ends every copy");
}

#[test]
fn a_copy_that_quit_is_removed_and_a_new_one_starts() {
    let host = Arc::new(FakeHost::default());
    let copies = AppCopies::new(host.clone(), quick());
    let a = copies.lease("s", "x").unwrap();
    host.dead.lock().unwrap().push(a.pid);
    let b = copies.lease("s", "x").unwrap();
    assert_ne!(a.pid, b.pid);
}

#[test]
fn copies_per_session_are_bounded() {
    let host = Arc::new(FakeHost::default());
    let copies = AppCopies::new(host, quick());
    for i in 0..MAX_COPIES_PER_SESSION {
        copies.lease("s", &format!("app{i}")).unwrap();
    }
    assert!(copies.lease("s", "one-more").is_err());
    assert!(copies.lease("other", "one-more").is_ok());
}

#[test]
fn a_session_without_copies_costs_nothing() {
    let host = Arc::new(FakeHost::default());
    let copies = AppCopies::new(host, quick());
    let step = copies.step("nobody");
    drop(step);
    assert_eq!(copies.stats(), Stats::default());
}
